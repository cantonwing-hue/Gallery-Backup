import 'dart:io';
import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'package:google_sign_in/google_sign_in.dart';
import 'package:googleapis/drive/v3.dart' as drive;
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter/services.dart';

import 'models.dart';

const defaultBackupFolder = 'Cloud Photo Vault';
const driveFileScope = 'https://www.googleapis.com/auth/drive.file';
const googleWebClientId = String.fromEnvironment('GOOGLE_WEB_CLIENT_ID');

class DriveBackupException implements Exception {
  final String stage;
  final Object cause;
  const DriveBackupException(this.stage, this.cause);

  @override
  String toString() => '$stage: $cause';
}

class DriveFolderSelection {
  final String id;
  final String name;
  const DriveFolderSelection(this.id, this.name);
}

class DriveWriteTestResult {
  final String email;
  final String folderPath;
  final String folderId;
  const DriveWriteTestResult(this.email, this.folderPath, this.folderId);
}

class _BearerClient extends http.BaseClient {
  final String accessToken;
  final http.Client _inner = http.Client();

  _BearerClient(this.accessToken);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    request.headers['Authorization'] = 'Bearer $accessToken';
    return _inner.send(request);
  }

  @override
  void close() => _inner.close();
}

class DriveGateway {
  final GoogleSignIn _signIn = GoogleSignIn.instance;
  late final SharedPreferencesAsync _prefs = SharedPreferencesAsync();
  GoogleSignInAccount? _account;
  bool _initialized = false;
  String backupFolder = defaultBackupFolder;

  GoogleSignInAccount? get account => _account;

  Future<void> initialize() async {
    if (_initialized) return;
    if (googleWebClientId.isEmpty) {
      throw StateError('Missing GOOGLE_WEB_CLIENT_ID. See README.md');
    }
    await _signIn.initialize(serverClientId: googleWebClientId);
    _initialized = true;
  }

  Future<GoogleSignInAccount?> restore() async {
    await initialize();
    _account = await _signIn.attemptLightweightAuthentication();
    return _account;
  }

  /// Only call this on a user button press: Android may show an OAuth screen.
  Future<GoogleSignInAccount> connectInteractively() async {
    await initialize();
    final account = await _signIn.authenticate();
    await account.authorizationClient.authorizeScopes([driveFileScope]);
    _account = account;
    return account;
  }

  /// Call only from an explicit foreground user action (for example, the
  /// "Test Drive write access" or manual Backup buttons). Lightweight account
  /// restoration does not guarantee Drive scopes are still authorised.
  Future<void> ensureDriveAuthorizationInteractively() async {
    await initialize();
    final user = _account;
    if (user == null) {
      throw StateError('Connect your Google account first.');
    }
    final existing = await user.authorizationClient.authorizationForScopes(
      [driveFileScope],
    );
    if (existing != null) return;
    try {
      await user.authorizationClient.authorizeScopes([driveFileScope]);
    } catch (error) {
      throw DriveBackupException(
        'Request Google Drive permission',
        error,
      );
    }
  }

  /// Show the native Google Picker on an explicit user action. drive.file
  /// then grants access to the selected existing folder, not all of Drive.
  Future<DriveFolderSelection?> pickExistingFolder() async {
    if (_account == null) throw StateError('Connect Google Drive first.');
    await ensureDriveAuthorizationInteractively();
    final folderId =
        await const MethodChannel('cloud_photo_vault/drive_folder_picker')
            .invokeMethod<String>(
                'pickExistingFolder', {'email': _account!.email});
    if (folderId == null || folderId.isEmpty) return null; // cancelled
    return _api((api) async {
      final folder = await _at('Verify selected Google Drive folder', () =>
          api.files.get(folderId,
              $fields: 'id,name,mimeType,trashed,capabilities(canAddChildren)'))
          as drive.File;
      if (folder.id != folderId ||
          folder.mimeType != 'application/vnd.google-apps.folder' ||
          folder.trashed != false ||
          folder.capabilities?.canAddChildren == false) {
        throw StateError('The selected Drive folder is not writable.');
      }
      return DriveFolderSelection(folderId, folder.name ?? 'Selected folder');
    });
  }

  /// Create a folder either in My Drive or inside a parent explicitly chosen
  /// with the official Google Picker. No broad Drive-wide permission needed.
  Future<DriveFolderSelection> createBackupFolder({
    required String name,
    String? parentId,
  }) async {
    final cleanName = name.trim();
    if (cleanName.isEmpty || cleanName.length > 120) {
      throw ArgumentError('Folder name must contain 1–120 characters.');
    }
    await ensureDriveAuthorizationInteractively();
    return _api((api) async {
      if (parentId != null) {
        final parent = await _at('Verify destination parent folder', () =>
            api.files.get(parentId,
                $fields: 'id,mimeType,trashed,capabilities(canAddChildren)'))
            as drive.File;
        if (parent.id != parentId ||
            parent.mimeType != 'application/vnd.google-apps.folder' ||
            parent.trashed != false ||
            parent.capabilities?.canAddChildren == false) {
          throw StateError('The selected parent folder is not writable.');
        }
      }
      final created = await _at('Create Google Drive folder', () =>
          api.files.create(
            drive.File()
              ..name = cleanName
              ..mimeType = 'application/vnd.google-apps.folder'
              ..parents = [parentId ?? 'root'],
            $fields: 'id,name,mimeType',
          ));
      if (created.id == null) {
        throw StateError('Google Drive did not return the new folder ID.');
      }
      return DriveFolderSelection(created.id!, created.name ?? cleanName);
    });
  }

  String get _recentFolderKey =>
      'vault.recentDestinations.${_account?.id ?? 'signed-out'}';

  /// Recent selections are saved per Google account, never across accounts.
  /// Only non-sensitive folder names and Drive IDs are stored locally.
  Future<List<DriveFolderSelection>> recentUploadFolders() async {
    if (_account == null) return const [];
    final raw = await _prefs.getString(_recentFolderKey);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return decoded.whereType<Map>().map((value) =>
          DriveFolderSelection(value['id'] as String, value['name'] as String))
          .take(6).toList();
    } catch (_) {
      return const [];
    }
  }

  Future<void> rememberUploadFolder(DriveFolderSelection folder) async {
    if (_account == null) return;
    final recent = await recentUploadFolders();
    final next = <DriveFolderSelection>[
      folder,
      ...recent.where((item) => item.id != folder.id),
    ].take(6).toList();
    await _prefs.setString(
      _recentFolderKey,
      jsonEncode(next.map((item) =>
          {'id': item.id, 'name': item.name}).toList()),
    );
  }

  Future<void> disconnect() async {
    await initialize();
    await _signIn.signOut();
    _account = null;
  }

  Future<T> _api<T>(Future<T> Function(drive.DriveApi api) callback) async {
    final user = _account;
    if (user == null) throw StateError('Connect your Google account first.');
    // No interactive OAuth dialogs are permitted during background work.
    final auth = await user.authorizationClient.authorizationForScopes([driveFileScope]);
    if (auth == null) {
      throw StateError('Google Drive needs permission. Open the app and reconnect.');
    }
    final client = _BearerClient(auth.accessToken);
    try {
      return await callback(drive.DriveApi(client));
    } finally {
      client.close();
    }
  }

  Future<T> _at<T>(String stage, Future<T> Function() action) async {
    try {
      return await action();
    } on DriveBackupException {
      rethrow;
    } catch (error) {
      throw DriveBackupException(stage, error);
    }
  }

  String _quote(String value) => value.replaceAll(r'\', r'\\').replaceAll("'", r"\'");

  Future<String> _ensureFolder(drive.DriveApi api, String name, String? parent) async {
    final qParent = parent == null ? "'root' in parents" : "'${_quote(parent)}' in parents";
    final result = await _at('Find Drive folder $name', () => api.files.list(
      q: "mimeType = 'application/vnd.google-apps.folder' and name = '${_quote(name)}' and $qParent and trashed = false",
      $fields: 'files(id,name),nextPageToken', pageSize: 100,
    ));
    for (final folder in result.files ?? <drive.File>[]) {
      if (folder.id != null) return folder.id!;
    }
    final created = await _at('Create Drive folder $name', () => api.files.create(
      drive.File()
        ..name = name
        ..mimeType = 'application/vnd.google-apps.folder'
        ..parents = [parent ?? 'root'],
      $fields: 'id',
    ));
    if (created.id == null) throw StateError('Unable to create Drive folder $name.');
    return created.id!;
  }

  /// A name alone cannot identify a folder. Persist the Drive ID per
  /// Google account and backup folder name, and re-check on each run.
  Future<String> _rootFolder(drive.DriveApi api, String name) async {
    final key = 'vault.folder.${_account!.id}.${Uri.encodeComponent(name)}';
    final cached = await _prefs.getString(key);
    if (cached != null && cached.isNotEmpty) {
      try {
        final file = await _at('Verify saved Drive folder', () =>
            api.files.get(cached, $fields: 'id,name,mimeType,trashed'))
            as drive.File;
        if (file.id == cached &&
            file.name == name &&
            file.trashed == false &&
            file.mimeType == 'application/vnd.google-apps.folder') {
          return cached;
        }
      } on DriveBackupException catch (error) {
        // A deleted folder may be recreated; do not hide 401/403/network.
        if (error.cause is! drive.DetailedApiRequestError ||
            (error.cause as drive.DetailedApiRequestError).status != 404) {
          rethrow;
        }
      }
    }
    final id = await _ensureFolder(api, name, null);
    await _prefs.setString(key, id);
    return id;
  }

  Future<String> _destinationFolder(
    drive.DriveApi api,
    DateTime created,
    String rootName,
  ) async {
    final root = await _rootFolder(api, rootName);
    final year = await _ensureFolder(api, '${created.year}', root);
    final month = created.month.toString().padLeft(2, '0');
    return _ensureFolder(api, month, year);
  }

  /// Drive appProperties make retries idempotent even if the phone crashes
  /// after successful upload but before SQLite gets updated.
  Future<drive.File?> _findExisting(
    drive.DriveApi api,
    String md5,
    int bytes, {
    String? folderId,
  }) async {
    final parent = folderId == null ? '' : " and '${_quote(folderId)}' in parents";
    final files = await _at('Search existing Drive copies', () => api.files.list(
      q: "appProperties has { key='sourceMd5' and value='${_quote(md5)}' } and trashed = false$parent",
      $fields: 'nextPageToken,files(id,md5Checksum,size,trashed,name)',
      pageSize: 100,
    ));
    for (final file in files.files ?? <drive.File>[]) {
      if (file.id != null && cloudCopyMatches(
        localMd5: md5,
        localBytes: bytes,
        remoteMd5: file.md5Checksum,
        remoteBytes: int.tryParse(file.size ?? ''),
        remoteTrashed: file.trashed,
      )) {
        return file;
      }
    }
    return null;
  }

  Future<({String id, bool uploaded})> uploadOrFind({
    required File original,
    required int bytes,
    required String md5,
    required String name,
    required String mimeType,
    required DateTime takenAt,
    String? destination,
    String? existingFolderId,
    required Map<(int, int), String> folders,
  }) async {
    return _api((api) async {
      final month = (takenAt.year, takenAt.month);
      Future<String> resolveFolder() async {
        return folders[month] ??=
            await _destinationFolder(api, takenAt, destination ?? backupFolder);
      }

      // Existing Drive folder: upload directly there (no forced YYYY/MM).
      // Named folder option retains the original YYYY/MM auto-organisation.
      final folderId = existingFolderId ?? await resolveFolder();
      if (existingFolderId != null) {
        final folder = await _at('Check selected Drive folder permission', () =>
            api.files.get(existingFolderId,
                $fields: 'id,mimeType,trashed,capabilities(canAddChildren)'))
            as drive.File;
        if (folder.id != existingFolderId ||
            folder.mimeType != 'application/vnd.google-apps.folder' ||
            folder.trashed != false ||
            folder.capabilities?.canAddChildren == false) {
          throw StateError('Selected Drive folder is no longer writable.');
        }
      }
      final existing = await _findExisting(api, md5, bytes, folderId: folderId);
      if (existing != null) return (id: existing.id!, uploaded: false);

      final uploaded = await _at('Upload original photo to Drive', () => api.files.create(
        drive.File()
          ..name = name
          ..parents = [folderId]
          ..mimeType = mimeType
          ..appProperties = {'sourceMd5': md5},
        uploadMedia: drive.Media(original.openRead(), bytes, contentType: mimeType),
        $fields: 'id,md5Checksum,size,trashed',
      ));
      if (uploaded.id == null) throw const DriveBackupException('Confirm Drive upload', 'Drive returned no file ID');
      // Drive may omit optional checksum/trashed fields from a create response.
      // Never call that a failed upload without checking the stored file.
      final verified = await _at('Read new Drive file metadata', () =>
          api.files.get(uploaded.id!, $fields: 'id,md5Checksum,size,trashed'))
          as drive.File;
      if (!cloudCopyMatches(
        localMd5: md5,
        localBytes: bytes,
        remoteMd5: verified.md5Checksum,
        remoteBytes: int.tryParse(verified.size ?? ''),
        remoteTrashed: verified.trashed,
      )) {
        // Do not mark this asset as backed up; next run will recheck Drive.
        throw const DriveBackupException('Verify Drive upload', 'Drive GET returned missing or mismatched MD5, file size or trash status. Phone original is safe.');
      }
      return (id: uploaded.id!, uploaded: true);
    });
  }

  /// On-demand full write/read verification, independent of photo access.
  /// Only the tiny file created during this call can be removed.
  Future<DriveWriteTestResult> testWriteAccess() async {
    return _api((api) async {
      final rootName = backupFolder;
      final today = DateTime.now();
      final root = await _rootFolder(api, rootName);
      final folderId = await _destinationFolder(api, today, rootName);
      const payload = <int>[67, 80, 86, 10]; // 4 bytes, no private photos.
      final expectedMd5 = md5.convert(payload).toString();
      String? temporaryId;
      try {
        final created = await _at('Create temporary Drive test file', () =>
            api.files.create(
              drive.File()
                ..name = '.cloud_photo_vault_write_test'
                ..parents = [folderId]
                ..mimeType = 'text/plain',
              uploadMedia: drive.Media(
                  Stream.value(payload), payload.length, contentType: 'text/plain'),
              $fields: 'id,md5Checksum,size,trashed',
            ));
        temporaryId = created.id;
        if (temporaryId == null) {
          throw const DriveBackupException('Upload Drive test file', 'Drive returned no ID');
        }
        final checked = await _at('Read Drive test file back', () =>
            api.files.get(temporaryId!, $fields: 'id,md5Checksum,size,trashed'))
            as drive.File;
        if (!cloudCopyMatches(
          localMd5: expectedMd5,
          localBytes: payload.length,
          remoteMd5: checked.md5Checksum,
          remoteBytes: int.tryParse(checked.size ?? ''),
          remoteTrashed: checked.trashed,
        )) {
          throw const DriveBackupException(
              'Verify Drive test upload', 'Remote MD5 or size did not match');
        }
        final month = today.month.toString().padLeft(2, '0');
        return DriveWriteTestResult(
            _account!.email, 'My Drive/$rootName/${today.year}/$month', root);
      } finally {
        if (temporaryId != null) {
          try {
            await api.files.delete(temporaryId);
          } catch (_) {
            // If cleanup fails, only a harmless 4-byte test file remains.
          }
        }
      }
    });
  }

  Future<bool> verifyRemote(String fileId, String md5, int bytes) async {
    try {
      return await _api((api) async {
        final remote = await api.files.get(
          fileId, $fields: 'id,md5Checksum,size,trashed',
        ) as drive.File;
        return cloudCopyMatches(
          localMd5: md5,
          localBytes: bytes,
          remoteMd5: remote.md5Checksum,
          remoteBytes: int.tryParse(remote.size ?? ''),
          remoteTrashed: remote.trashed,
        );
      });
    } on drive.DetailedApiRequestError catch (e) {
      if (e.status == 404) return false;
      rethrow;
    }
  }
}
