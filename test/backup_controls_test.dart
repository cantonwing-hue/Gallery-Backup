import 'package:cloud_photo_vault/core/auto_backup.dart';
import 'package:cloud_photo_vault/core/models.dart';
import 'package:cloud_photo_vault/core/vault_controller.dart';
import 'package:cloud_photo_vault/ui/vault_home.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _TestPreferences extends VaultPreferences {
  @override
  Future<String> get lastRun async => 'Never';
}

class _TestController extends VaultController {
  @override
  VaultPreferences get settings => _preferences;

  final _preferences = _TestPreferences();
}

class _DestinationController extends _TestController {
  @override
  bool get connected => true;

  @override
  String get email => 'test@example.com';

  @override
  Iterable<String> get selected => const ['photo-1', 'photo-2'];

  final starts = <(String, bool)>[];

  @override
  Future<void> startBackup({
    required String destination,
    String? existingFolderId,
    bool selectedOnly = false,
  }) async {
    starts.add((destination, selectedOnly));
  }
}

class _DateFilterController extends _TestController {
  _DateFilterController() {
    // Set a past date so widget tests never select a future day.
    galleryDate = DateTime(2026, 4, 25);
  }

  @override
  Future<void> changeGallery({required bool oldest, DateTime? date}) async {
    oldestFirst = oldest;
    galleryDate = date;
    notifyListeners();
  }
}

void main() {
  testWidgets('each manual backup asks for its own destination', (tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final controller = _DestinationController();
    await tester.pumpWidget(MaterialApp(home: VaultHome(controller: controller)));

    await tester.tap(find.text('Back up entire gallery'));
    await tester.pumpAndSettle();
    expect(find.text('Choose backup destination'), findsOneWidget);
    expect(find.textContaining('Every accessible photo'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(controller.starts, isEmpty);

    await tester.tap(find.text('Photos'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Back up 2 selected'));
    await tester.pumpAndSettle();
    expect(find.textContaining('2 selected photos and videos'), findsOneWidget);
    await tester.enterText(find.byType(TextFormField), 'Holiday photos');
    await tester.tap(find.text('Use named folder'));
    await tester.pumpAndSettle();
    expect(controller.starts, [('Holiday photos', true)]);

    await tester.tap(find.text('Back up 2 selected'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextFormField>(find.byType(TextFormField)).initialValue, 'Cloud Photo Vault');
  });

  testWidgets('manual backup offers an existing Drive folder picker', (tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final controller = _DestinationController();
    await tester.pumpWidget(MaterialApp(home: VaultHome(controller: controller)));
    await tester.tap(find.text('Back up entire gallery'));
    await tester.pumpAndSettle();
    expect(find.text('Browse existing Drive folder'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
  });

  testWidgets('backup failures list the file and the reported reason', (tester) async {
    final controller = _TestController();
    controller.backupFailures.add(
      const BackupFailure('photo.jpg', 'Cannot access the original file.'),
    );
    await tester.pumpWidget(MaterialApp(home: VaultHome(controller: controller)));

    await tester.tap(find.text('View 1 backup failures'));
    await tester.pumpAndSettle();
    expect(find.text('photo.jpg'), findsOneWidget);
    expect(find.text('Cannot access the original file.'), findsOneWidget);
  });


  testWidgets('cleanup shortcut only selects the last selected batch', (
    tester,
  ) async {
    final controller = _TestController()
      ..lastSelectedBatch = {'recent'}
      ..readyForCleanup = ['recent', 'older', 'oldest']
          .map(
            (id) => BackupRecord(
              assetId: id,
              accountId: 'account',
              driveFileId: 'drive-$id',
              md5: 'example',
              bytes: 1024,
              originalName: '$id.jpg',
              verifiedAt: DateTime.utc(2026),
            ),
          )
          .toList();

    await tester.pumpWidget(
      MaterialApp(home: VaultHome(controller: controller)),
    );
    await tester.tap(find.text('Clean up'));
    await tester.pumpAndSettle();
    expect(find.text('0 selected · 3 available for review'), findsOneWidget);

    await tester.tap(find.text('Select last backup batch (1)'));
    await tester.pumpAndSettle();
    expect(find.text('1 selected · 3 available for review'), findsOneWidget);

    await tester.tap(find.text('Review & move 1 to Bin'));
    await tester.pumpAndSettle();
    expect(find.textContaining('1 items selected.'), findsOneWidget);
    expect(find.text('Keep originals'), findsOneWidget);
  });

  testWidgets('safe cleanup Select all picks every available item but does not move them', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(800, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final controller = _TestController()
      ..readyForCleanup = List.generate(
        4,
        (i) => BackupRecord(
          assetId: 'photo-$i',
          accountId: 'account',
          driveFileId: 'drive-$i',
          md5: 'example',
          bytes: 1024,
          originalName: 'photo-$i.jpg',
          verifiedAt: DateTime.utc(2026),
        ),
      );
    await tester.pumpWidget(MaterialApp(home: VaultHome(controller: controller)));
    await tester.tap(find.text('Clean up'));
    await tester.pumpAndSettle();

    expect(find.text('0 selected · 4 available for review'), findsOneWidget);
    await tester.tap(find.text('Select all (4)'));
    await tester.pumpAndSettle();
    expect(find.text('4 selected · 4 available for review'), findsOneWidget);
    expect(find.text('Review & move 4 to Bin'), findsOneWidget);
    // Selecting all is not a delete action: every item is still available.
    expect(controller.readyForCleanup.length, 4);

    await tester.tap(find.text('Clear selection'));
    await tester.pumpAndSettle();
    expect(find.text('0 selected · 4 available for review'), findsOneWidget);
    expect(find.text('Review & move 0 to Bin'), findsOneWidget);
  });

  testWidgets('Photos gallery date picker filters one exact day', (tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final controller = _DateFilterController();
    await tester.pumpWidget(MaterialApp(home: VaultHome(controller: controller)));
    await tester.tap(find.text('Photos'));
    await tester.pumpAndSettle();

    expect(find.text('All dates'), findsOneWidget);
    // Sort is the first chip; the date-filter chip is the second.
    await tester.tap(find.byType(ActionChip).at(1));
    await tester.pumpAndSettle();
    expect(find.text('Choose a day to show'), findsOneWidget);

    // Choose a different day within April 2026, not the whole month.
    await tester.tap(find.text('24').last);
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    final chosen = controller.galleryDate;
    expect(chosen, isNotNull);
    expect(chosen!.year, 2026);
    expect(chosen.month, 4);
    expect(chosen.day, 24);
    expect(find.text('Choose date'), findsNothing);
    expect(find.text('All dates'), findsOneWidget);

    await tester.tap(find.text('All dates'));
    await tester.pumpAndSettle();
    expect(controller.galleryDate, isNull);
    expect(find.text('Choose date'), findsOneWidget);
  });

  testWidgets('Photos keeps a determinate progress bar for selected backup', (
    tester,
  ) async {
    final controller = _TestController()
      ..backingUp = true
      ..progress = const BackupProgress(
        done: 14,
        total: 104,
        uploaded: 12,
        skipped: 2,
        errors: 0,
        currentFile: 'older-photo.jpg',
      );

    await tester.pumpWidget(
      MaterialApp(home: VaultHome(controller: controller)),
    );
    await tester.tap(find.text('Photos'));
    await tester.pumpAndSettle();

    expect(find.text('14 of 104 checked · 12 uploaded'), findsOneWidget);
    expect(
      tester
          .widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator))
          .value,
      14 / 104,
    );
  });
}
