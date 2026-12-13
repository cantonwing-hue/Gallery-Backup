import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:photo_manager/photo_manager.dart';

import 'active_upload_service.dart';
import 'auto_backup.dart';
import 'backup_database.dart';
import 'drive_gateway.dart';
import 'media_backup.dart';
import 'models.dart';

class VaultController extends ChangeNotifier {
  final DriveGateway drive = DriveGateway();
  final BackupDatabase database = BackupDatabase();
  final VaultPreferences settings = VaultPreferences();
  late final BackupEngine engine = BackupEngine(database: database, drive: drive);

  bool busy = false;
  bool backingUp = false;
  bool autoEnabled = false;
  bool wifiOnly = true;
  String notice = '';
  bool driveWriteTestPassed = false;
  String? driveTestPath;
  BackupProgress? progress;
  final backupFailures = <BackupFailure>[];
  int totalPhotos = 0;
  int matchingPhotos = 0;
  bool oldestFirst = false;
  DateTime? galleryDate;
  bool loadingPhotos = false;
  Set<String> lastSelectedBatch = const {};
  int backedUp = 0;
  List<AssetEntity> assets = [];
  List<BackupRecord> readyForCleanup = [];
  final Map<String, AssetEntity> _selectedAssets = {};
  Iterable<String> get selected => _selectedAssets.keys;
  bool _cancel = false;
  int _page = 0;
  bool _hasMore = true;

  String? get email => drive.account?.email;
  bool get connected => drive.account != null;
  bool get canLoadMore => _hasMore && !loadingPhotos;
  String get backupFolder => drive.backupFolder;

  FilterOptionGroup get _galleryFilter {
    final date = galleryDate;
    return FilterOptionGroup(
      orders: [OrderOption(asc: oldestFirst)],
      createTimeCond: date == null ? null : DateTimeCond(
        // Filter one calendar day, not a whole month. Use local times
        // so photos taken around midnight appear on the intended day.
        min: DateTime(date.year, date.month, date.day),
        max: DateTime(date.year, date.month, date.day + 1)
            .subtract(const Duration(milliseconds: 1)),
      ),
    );
  }

  Future<void> changeGallery({required bool oldest, DateTime? date}) async {
    if (busy || loadingPhotos || backingUp) return;
    oldestFirst = oldest;
    galleryDate = date == null
        ? null
        : DateTime(date.year, date.month, date.day);
    await scanPhotos();
  }

  Future<void> changeBackupFolder(String name) async {
    if (busy || backingUp || name.trim().isEmpty) return;
    busy = true;
    notifyListeners();
    try {
      final folder = name.trim();
      await settings.setBackupFolder(folder);
      drive.backupFolder = folder;
      notice = 'New uploads will go to My Drive / $folder';
    } catch (error) {
      notice = 'Could not save the Drive folder: $error';
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> initialize() async {
    busy = true;
    notifyListeners();
    try {
      autoEnabled = await settings.autoEnabled;
      wifiOnly = await settings.wifiOnly;
      drive.backupFolder = await settings.backupFolder;
      try {
        await drive.restore();
      } catch (error) {
        notice = 'Google sign-in setup needed: $error';
      }
      if (connected) await refreshCounts();
      if (autoEnabled) {
        await configureBackgroundBackup(enabled: true, wifiOnly: wifiOnly);
      }
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> connect() async {
    busy = true;
    notifyListeners();
    try {
      await drive.connectInteractively();
      driveWriteTestPassed = false;
      driveTestPath = null;
      notice = 'Signed in to ${drive.account!.email}. Test Drive write access to verify backup permissions.';
      await refreshCounts();
    } catch (error) {
      notice = 'Google connection failed: $error';
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> testDriveWriteAccess() async {
    if (!connected || busy || backingUp) return;
    busy = true;
    driveWriteTestPassed = false;
    driveTestPath = null;
    notice = 'Checking Drive folder and uploading a 4-byte test file…';
    notifyListeners();
    try {
      // The user tapped Test, so requesting consent here is safe. The Drive
      // gateway deliberately never prompts during the background worker.
      await drive.ensureDriveAuthorizationInteractively();
      final result = await drive.testWriteAccess();
      driveWriteTestPassed = true;
      driveTestPath = '${result.folderPath} (folder ID: ${result.folderId})';
      notice = 'Drive write test passed for ${result.email}. Upload, read-back, MD5 and size verified.';
    } catch (error) {
      notice = 'Drive write test failed: ${backupFailureReason(error)}';
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// Manual picker selection is scoped to a single upload batch.
  /// The default folder used by periodic backup is unchanged.
  Future<DriveFolderSelection?> pickExistingUploadFolder() async {
    if (busy || backingUp || !connected) return null;
    busy = true;
    notifyListeners();
    try {
      return await drive.pickExistingFolder();
    } catch (error) {
      notice = 'Could not select Drive folder: ${backupFailureReason(error)}';
      return null;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// UI-only folder operations. Never mutate the automatic backup folder.
  Future<List<DriveFolderSelection>> recentUploadFolders() =>
      drive.recentUploadFolders();

  Future<void> rememberUploadFolder(DriveFolderSelection folder) =>
      drive.rememberUploadFolder(folder);

  Future<DriveFolderSelection?> createDriveUploadFolder({
    required String name,
    String? parentId,
  }) async {
    if (busy || backingUp || !connected) return null;
    busy = true;
    notifyListeners();
    try {
      final folder = await drive.createBackupFolder(
        name: name, parentId: parentId,
      );
      notice = 'Created Google Drive folder "${folder.name}".';
      return folder;
    } catch (error) {
      notice = 'Could not create Drive folder: ${backupFailureReason(error)}';
      return null;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> disconnect() async {
    await drive.disconnect();
    driveWriteTestPassed = false;
    driveTestPath = null;
    _selectedAssets.clear();
    lastSelectedBatch = const {};
    readyForCleanup.clear();
    backupFailures.clear();
    backedUp = 0;
    autoEnabled = false;
    await settings.setAuto(false);
    await configureBackgroundBackup(enabled: false, wifiOnly: wifiOnly);
    notifyListeners();
  }

  Future<void> scanPhotos() async {
    if (busy || loadingPhotos || backingUp) return;
    busy = true;
    notice = '';
    notifyListeners();
    try {
      if (!await requestPhotoAccess()) {
        notice = 'Please allow photos and videos access to scan your gallery.';
        return;
      }
      totalPhotos = await PhotoManager.getAssetCount();
      matchingPhotos = galleryDate == null ? totalPhotos :
          await PhotoManager.getAssetCount(filterOption: _galleryFilter);
      assets.clear();
      _page = 0;
      _hasMore = true;
      await loadMore();
      if (notice.isEmpty) notice = '$matchingPhotos photos/videos match this view';
    } catch (error) {
      notice = 'Unable to scan photos: $error';
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> loadMore() async {
    if (!_hasMore || loadingPhotos) return;
    loadingPhotos = true;
    notifyListeners();
    try {
      final next = await PhotoManager.getAssetListPaged(
        page: _page, pageCount: 80, filterOption: _galleryFilter,
      );
      _page++;
      assets.addAll(next);
      _hasMore = next.isNotEmpty && assets.length < matchingPhotos;
    } catch (error) {
      _hasMore = false;
      notice = 'Photo loading issue: $error';
    } finally {
      loadingPhotos = false;
      notifyListeners();
    }
  }

  void toggleSelect(AssetEntity asset) {
    if (_selectedAssets.remove(asset.id) == null) {
      _selectedAssets[asset.id] = asset;
    }
    notifyListeners();
  }

  void selectVisible() {
    _selectedAssets.addEntries(assets.map((asset) => MapEntry(asset.id, asset)));
    notifyListeners();
  }

  void clearSelected() {
    _selectedAssets.clear();
    notifyListeners();
  }

  void cancelBackup() {
    _cancel = true;
    notice = 'Stopping after the current file…';
    notifyListeners();
  }

  Future<void> startBackup({
    required String destination,
    String? existingFolderId,
    bool selectedOnly = false,
  }) async {
    if (backingUp || busy) return;
    backingUp = true;
    _cancel = false;
    progress = null;
    backupFailures.clear();
    notice = '';
    notifyListeners();
    var serviceActive = false;
    var lastNotificationAt = 0;
    try {
      final list = selectedOnly
          ? _selectedAssets.values.toList()
          : null;
      if (selectedOnly && list!.isEmpty) {
        notice = 'Select photos in the Photos tab first.';
        return;
      }
      lastSelectedBatch = const {};
      // This is a manual user action. Re-request Drive authorisation when
      // Android restored Google sign-in without the Drive OAuth grant.
      await drive.ensureDriveAuthorizationInteractively();
      // Start while the user is actively in the app. Android restricts
      // starting foreground services once the app is already backgrounded.
      // If this fails, do not silently start an unprotected long upload.
      await ActiveUploadService.start(destination: destination);
      serviceActive = true;
      final result = await engine.run(
        selected: list,
        destination: destination,
        existingFolderId: existingFolderId,
        onFailure: backupFailures.add,
        wifiOnly: wifiOnly,
        cancelled: () => _cancel,
        onProgress: (p) {
          progress = p;
          notifyListeners();
          if (serviceActive) {
            final now = DateTime.now().millisecondsSinceEpoch;
            if (now - lastNotificationAt >= 900 || p.done == p.total) {
              lastNotificationAt = now;
              // Notification failures never mark a remote backup as verified.
              unawaited(
                ActiveUploadService.progress(
                  done: p.done,
                  total: p.total,
                  uploaded: p.uploaded,
                  destination: destination,
                ).catchError((Object error) {
                  debugPrint('Unable to update backup notification: $error');
                }),
              );
            }
          }
        },
      );
      if (list != null) {
        lastSelectedBatch = list.take(result.done).map((asset) => asset.id).toSet();
      }
      notice = result.pausedForNetwork
          ? 'Paused: internet/DNS connection lost. ${result.uploaded} uploaded, '
              '${result.errors} failed. Processed ${result.done} of '
              '${result.total}. Check connection and retry.'
          : 'Finished: ${result.uploaded} uploaded, '
              '${result.skipped} already safe, ${result.errors} errors';
      await settings.setLastRun(notice);
      // Keep the original manual selection whenever anything failed or
      // stopped, so users can retry the same batch without selecting again.
      // Verified remote copies are detected during a retry.
      if (result.errors == 0 && !_cancel && !result.pausedForNetwork) {
        _selectedAssets.clear();
      }
      await refreshCounts();
    } catch (error) {
      notice = 'Backup stopped: $error';
    } finally {
      if (serviceActive) {
        final p = progress;
        try {
          await ActiveUploadService.finish(
            title: (p?.errors ?? 0) > 0 || _cancel
                ? 'Cloud Photo Vault · Backup paused'
                : 'Cloud Photo Vault · Backup finished',
            detail: notice.isEmpty
                ? 'Back up checked ${p?.done ?? 0} files.'
                : notice,
          );
        } catch (error) {
          debugPrint('Unable to stop backup notification: $error');
        }
      }
      backingUp = false;
      notifyListeners();
    }
  }

  Future<void> refreshCounts() async {
    final id = drive.account?.id;
    if (id == null) return;
    backedUp = await database.countVerified(id);
    readyForCleanup = await database.pendingCleanup(id);
    notifyListeners();
  }

  Future<int> trashRecords(List<BackupRecord> records) async {
    if (busy || backingUp) return 0;
    busy = true;
    var moved = 0;
    notice = 'Rechecking each original and its Google Drive copy. '
        'Nothing will move to Bin unless both match.';
    notifyListeners();
    try {
      // 40 at a time avoids an enormous native permission confirmation request.
      for (var offset = 0; offset < records.length; offset += 40) {
        final chunk = records.skip(offset).take(40).toList();
        final movedInChunk = await engine.moveVerifiedToTrash(chunk);
        moved += movedInChunk.length;
        notice = '$moved moved to Android Bin; verifying remaining items…';
        notifyListeners();
      }
      notice = '$moved verified items moved to Android Bin. '
          'Any skipped items were kept on your phone.';
      await refreshCounts();
      return moved;
    } catch (error) {
      // A socket/DNS failure is NOT proof that an uploaded Drive copy is
      // missing. Keep everything not freshly verified, and never bypass MD5.
      if (isNetworkInterruption(error)) {
        notice = 'Clean-up paused: Google Drive is unreachable (network/DNS). '
            '$moved already moved to Bin; all remaining originals are kept. '
            'Check Wi-Fi or mobile data, then retry verification.';
      } else {
        notice = 'Clean-up stopped after $moved moved to Bin: '
            '${backupFailureReason(error)}. Other originals are kept.';
      }
      // Preserve the actual count moved by any completed Android batch.
      await refreshCounts();
      return moved;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> changeAuto(bool enabled) async {
    autoEnabled = enabled;
    await settings.setAuto(enabled);
    await configureBackgroundBackup(enabled: enabled, wifiOnly: wifiOnly);
    notice = enabled ? 'Auto backup is scheduled. Android decides the actual run time.' : 'Automatic backup disabled';
    notifyListeners();
  }

  Future<void> changeWifi(bool enabled) async {
    wifiOnly = enabled;
    await settings.setWifiOnly(enabled);
    if (autoEnabled) {
      await configureBackgroundBackup(enabled: true, wifiOnly: enabled);
    }
    notifyListeners();
  }
}
