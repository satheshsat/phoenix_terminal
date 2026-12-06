import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:termius_app/models/host_model.dart';
import 'package:termius_app/services/file_io.dart';
import 'package:termius_app/services/sftp_service.dart';
import 'package:termius_app/views/sftp_screen.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('SftpItem Tests', () {
    test('formattedSize formats bytes, KB, MB, and GB properly', () {
      final itemDir = SftpItem(
        name: 'testDir',
        path: '/testDir',
        isDirectory: true,
        size: 4096,
        modifiedTime: DateTime.now(),
        permissions: 'rwxr-xr-x',
      );
      expect(itemDir.formattedSize, '--');

      final itemBytes = SftpItem(
        name: 'small.txt',
        path: '/small.txt',
        isDirectory: false,
        size: 512,
        modifiedTime: DateTime.now(),
        permissions: 'rw-r--r--',
      );
      expect(itemBytes.formattedSize, '512 B');

      final itemKb = SftpItem(
        name: 'script.sh',
        path: '/script.sh',
        isDirectory: false,
        size: 2048,
        modifiedTime: DateTime.now(),
        permissions: 'rwxr-xr-x',
      );
      expect(itemKb.formattedSize, '2.0 KB');

      final itemMb = SftpItem(
        name: 'video.mp4',
        path: '/video.mp4',
        isDirectory: false,
        size: 5 * 1024 * 1024,
        modifiedTime: DateTime.now(),
        permissions: 'rw-r--r--',
      );
      expect(itemMb.formattedSize, '5.0 MB');
    });

    test('extension extracts file extension correctly', () {
      final itemSh = SftpItem(
        name: 'deploy.sh',
        path: '/deploy.sh',
        isDirectory: false,
        size: 100,
        modifiedTime: DateTime.now(),
        permissions: 'rwxr-xr-x',
      );
      expect(itemSh.extension, 'sh');

      final itemDir = SftpItem(
        name: 'my.folder',
        path: '/my.folder',
        isDirectory: true,
        size: 4096,
        modifiedTime: DateTime.now(),
        permissions: 'rwxr-xr-x',
      );
      expect(itemDir.extension, '');
    });
  });

  group('SftpService Virtual Filesystem Tests', () {
    final testHost = HostModel(
      id: 'test_host_1',
      alias: 'Test Server',
      hostname: '192.168.1.100',
      username: 'user',
      createdAt: DateTime.now(),
    );

    test('getInitialDirectory returns expected path for simulated host', () async {
      final initialDir = await SftpService.getInitialDirectory(
        host: testHost,
        isSimulated: true,
      );
      expect(initialDir, '/home/user');
    });

    test('listDirectory lists items in simulated /home/user', () async {
      final items = await SftpService.listDirectory(
        remotePath: '/home/user',
        isSimulated: true,
      );
      expect(items, isNotEmpty);
      expect(items.any((i) => i.name == 'deploy.sh'), isTrue);
    });

    test('writeFile and readFile work seamlessly in simulated mode', () async {
      final testPath = '/home/user/test_note.txt';
      final testContent = 'Hello from Phoenix Terminal SFTP!';
      final testBytes = Uint8List.fromList(utf8.encode(testContent));

      await SftpService.writeFile(
        remotePath: testPath,
        bytes: testBytes,
        isSimulated: true,
      );

      final readBytes = await SftpService.readFile(
        remotePath: testPath,
        isSimulated: true,
      );

      expect(utf8.decode(readBytes), testContent);
    });

    test('createDirectory, rename, and deleteItem work in simulated mode', () async {
      final newDir = '/home/user/temp_folder';
      await SftpService.createDirectory(
        path: newDir,
        isSimulated: true,
      );

      var list = await SftpService.listDirectory(
        remotePath: '/home/user',
        isSimulated: true,
      );
      expect(list.any((i) => i.name == 'temp_folder' && i.isDirectory), isTrue);

      final renamedDir = '/home/user/renamed_folder';
      await SftpService.rename(
        oldPath: newDir,
        newPath: renamedDir,
        isSimulated: true,
      );

      list = await SftpService.listDirectory(
        remotePath: '/home/user',
        isSimulated: true,
      );
      expect(list.any((i) => i.name == 'temp_folder'), isFalse);
      expect(list.any((i) => i.name == 'renamed_folder' && i.isDirectory), isTrue);

      final itemToDelete = list.firstWhere((i) => i.name == 'renamed_folder');
      await SftpService.deleteItem(
        item: itemToDelete,
        isSimulated: true,
      );

      list = await SftpService.listDirectory(
        remotePath: '/home/user',
        isSimulated: true,
      );
      expect(list.any((i) => i.name == 'renamed_folder'), isFalse);
    });

    test('writeFile reports chunked upload progress in simulated mode', () async {
      final testPath = '/home/user/large_upload.bin';
      final totalSize = 80 * 1024; // > 2 x 32KB chunks
      final payload = Uint8List.fromList(
        List<int>.generate(totalSize, (i) => i % 256),
      );
      final updates = <(int, int)>[];

      await SftpService.writeFile(
        remotePath: testPath,
        bytes: payload,
        isSimulated: true,
        onProgress: (sent, total) => updates.add((sent, total)),
      );

      expect(updates.length, greaterThanOrEqualTo(4));
      expect(updates.first, (0, totalSize));
      expect(updates.last, (totalSize, totalSize));
      for (int i = 1; i < updates.length; i++) {
        expect(updates[i].$1, greaterThanOrEqualTo(updates[i - 1].$1));
        expect(updates[i].$2, totalSize);
      }

      final readBack = await SftpService.readFile(
        remotePath: testPath,
        isSimulated: true,
      );
      expect(readBack, payload);
    });

    test('uploadStream reports incremental progress and handles empty streams',
        () async {
      final testPath = '/home/user/streamed.txt';
      final chunks = [
        Uint8List.fromList(utf8.encode('Hello ')),
        Uint8List.fromList(utf8.encode('Phoenix ')),
        Uint8List.fromList(utf8.encode('SFTP!')),
      ];
      final totalSize = chunks.fold<int>(0, (sum, c) => sum + c.length);
      final updates = <(int, int)>[];

      await SftpService.uploadStream(
        remotePath: testPath,
        stream: Stream<Uint8List>.fromIterable(chunks),
        totalBytes: totalSize,
        isSimulated: true,
        onProgress: (sent, total) => updates.add((sent, total)),
      );

      expect(updates.first, (0, totalSize));
      expect(updates.last, (totalSize, totalSize));
      expect(updates.any((u) => u.$1 == chunks.first.length), isTrue);

      final readBack = await SftpService.readFile(
        remotePath: testPath,
        isSimulated: true,
      );
      expect(utf8.decode(readBack), 'Hello Phoenix SFTP!');

      final emptyUpdates = <(int, int)>[];
      await SftpService.uploadStream(
        remotePath: '/home/user/empty.txt',
        stream: const Stream<Uint8List>.empty(),
        totalBytes: 0,
        isSimulated: true,
        onProgress: (sent, total) => emptyUpdates.add((sent, total)),
      );
      expect(emptyUpdates.last, (0, 0));
    });

    test('readFile reports chunked download progress in simulated mode',
        () async {
      final testPath = '/home/user/large_download.bin';
      final totalSize = 80 * 1024;
      final payload = Uint8List.fromList(
        List<int>.generate(totalSize, (i) => (i * 3) % 256),
      );
      await SftpService.writeFile(
        remotePath: testPath,
        bytes: payload,
        isSimulated: true,
      );

      final updates = <(int, int)>[];
      final downloaded = await SftpService.readFile(
        remotePath: testPath,
        isSimulated: true,
        onProgress: (read, total) => updates.add((read, total)),
      );

      expect(downloaded, payload);
      expect(updates.length, greaterThanOrEqualTo(4));
      expect(updates.first, (0, totalSize));
      expect(updates.last, (totalSize, totalSize));
      for (int i = 1; i < updates.length; i++) {
        expect(updates[i].$1, greaterThanOrEqualTo(updates[i - 1].$1));
        expect(updates[i].$2, totalSize);
      }
    });

    test('uploadStream aborts when cancelToken is cancelled mid-transfer',
        () async {
      final testPath = '/home/user/cancelled_upload.bin';
      final controller = StreamController<Uint8List>();
      final token = SftpTransferCancelToken();
      final updates = <(int, int)>[];

      final future = SftpService.uploadStream(
        remotePath: testPath,
        stream: controller.stream,
        totalBytes: 1024,
        isSimulated: true,
        cancelToken: token,
        onProgress: (sent, total) => updates.add((sent, total)),
      );

      controller.add(Uint8List(256));
      await Future<void>.delayed(Duration.zero);
      token.cancel();

      await expectLater(
        future,
        throwsA(isA<SftpTransferCancelledException>()),
      );
      await controller.close();

      expect(updates.any((u) => u.$1 == 256), isTrue);
      final items = await SftpService.listDirectory(
        remotePath: '/home/user',
        isSimulated: true,
      );
      expect(items.any((i) => i.name == 'cancelled_upload.bin'), isFalse);
    });

    test('readFile aborts when cancelToken is cancelled mid-download',
        () async {
      final testPath = '/home/user/cancel_download.bin';
      final payload = Uint8List(80 * 1024);
      await SftpService.writeFile(
        remotePath: testPath,
        bytes: payload,
        isSimulated: true,
      );

      final token = SftpTransferCancelToken();
      final updates = <(int, int)>[];

      final future = SftpService.readFile(
        remotePath: testPath,
        isSimulated: true,
        cancelToken: token,
        onProgress: (read, total) {
          updates.add((read, total));
          if (read > 0) {
            token.cancel();
          }
        },
      );

      await expectLater(
        future,
        throwsA(isA<SftpTransferCancelledException>()),
      );
      expect(updates.last.$1, lessThan(payload.length));
    });

    test('readFile streams chunks via onChunk to BinaryFileWriter and cleans up on abort',
        () async {
      final tempDir = await Directory.systemTemp.createTemp('sftp_dl_test_');
      try {
        final testPath = '/home/user/stream_to_disk.bin';
        final payload = Uint8List.fromList(
          List<int>.generate(80 * 1024, (i) => i % 251),
        );
        await SftpService.writeFile(
          remotePath: testPath,
          bytes: payload,
          isSimulated: true,
        );

        final writer = await openBinaryFileWriter(tempDir.path, 'out.bin');
        expect(writer, isNotNull);

        final updates = <(int, int)>[];
        final returned = await SftpService.readFile(
          remotePath: testPath,
          isSimulated: true,
          onChunk: writer!.addChunk,
          onProgress: (read, total) => updates.add((read, total)),
        );
        expect(returned, isEmpty);
        expect(updates.last, (payload.length, payload.length));

        final committedPath = await writer.commit();
        expect(await File(committedPath).readAsBytes(), payload);

        // Now verify abort removes .part file and does not create target file
        final abortWriter = await openBinaryFileWriter(tempDir.path, 'aborted.bin');
        expect(abortWriter, isNotNull);
        final token = SftpTransferCancelToken();
        await expectLater(
          SftpService.readFile(
            remotePath: testPath,
            isSimulated: true,
            onChunk: abortWriter!.addChunk,
            cancelToken: token,
            onProgress: (read, _) {
              if (read > 0) token.cancel();
            },
          ),
          throwsA(isA<SftpTransferCancelledException>()),
        );
        await abortWriter.abort();
        expect(await File('${tempDir.path}/aborted.bin').exists(), isFalse);
        expect(
          tempDir.listSync().where((f) => f.path.endsWith('.part')),
          isEmpty,
        );
      } finally {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      }
    });
  });

  group('SftpTransferProgressCard Widget Tests', () {
    testWidgets('displays upload filename, batch count, percentage, bytes, and speed',
        (WidgetTester tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: SftpTransferProgressCard(
              direction: SftpTransferDirection.upload,
              fileName: 'backup.tar.gz',
              fileIndex: 2,
              totalFiles: 3,
              bytesTransferred: 512 * 1024,
              totalBytes: 1024 * 1024,
              bytesPerSec: 256 * 1024,
            ),
          ),
        ),
      );

      expect(find.text('Uploading backup.tar.gz'), findsOneWidget);
      expect(find.text('File 2 of 3'), findsOneWidget);
      expect(find.text('50%'), findsOneWidget);
      expect(find.text('512.0 KB / 1.0 MB'), findsOneWidget);
      expect(find.text('256.0 KB/s'), findsOneWidget);

      final indicator = tester.widget<LinearProgressIndicator>(
        find.byType(LinearProgressIndicator),
      );
      expect(indicator.value, closeTo(0.5, 0.001));
    });

    testWidgets('displays download progress bar, paths, percentage, bytes, and speed',
        (WidgetTester tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: SftpTransferProgressCard(
              direction: SftpTransferDirection.download,
              fileName: 'server.log',
              sourcePath: '/var/log/server.log',
              destinationPath: '/home/user/Downloads/server.log',
              fileIndex: 1,
              totalFiles: 1,
              bytesTransferred: 768 * 1024,
              totalBytes: 1024 * 1024,
              bytesPerSec: 512 * 1024,
            ),
          ),
        ),
      );

      expect(find.text('Downloading server.log'), findsOneWidget);
      expect(
        find.text('From: /var/log/server.log  →  To: /home/user/Downloads/server.log'),
        findsOneWidget,
      );
      expect(find.text('File 1 of 1'), findsNothing);
      expect(find.text('75%'), findsOneWidget);
      expect(find.text('768.0 KB / 1.0 MB'), findsOneWidget);
      expect(find.text('512.0 KB/s'), findsOneWidget);

      final indicator = tester.widget<LinearProgressIndicator>(
        find.byType(LinearProgressIndicator),
      );
      expect(indicator.value, closeTo(0.75, 0.001));
    });

    test('formatSavedUri formats file and content URIs cleanly', () {
      expect(
        SftpTransferProgressCard.formatSavedUri(
          Uri.file('/home/sathesh/Downloads/report.pdf'),
        ),
        '/home/sathesh/Downloads/report.pdf',
      );
      expect(
        SftpTransferProgressCard.formatSavedUri(
          Uri.parse('content://com.android.externalstorage/document/123'),
        ),
        'content://com.android.externalstorage/document/123',
      );
    });

    testWidgets('shows Cancel button during active transfer and hides when complete',
        (WidgetTester tester) async {
      bool cancelled = false;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SftpTransferProgressCard(
              direction: SftpTransferDirection.download,
              fileName: 'archive.zip',
              fileIndex: 1,
              totalFiles: 1,
              bytesTransferred: 256 * 1024,
              totalBytes: 1024 * 1024,
              onCancel: () => cancelled = true,
            ),
          ),
        ),
      );

      expect(find.text('Cancel'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      expect(cancelled, isTrue);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SftpTransferProgressCard(
              direction: SftpTransferDirection.upload,
              fileName: 'archive.zip',
              fileIndex: 1,
              totalFiles: 1,
              bytesTransferred: 1024 * 1024,
              totalBytes: 1024 * 1024,
              onCancel: () {},
            ),
          ),
        ),
      );

      expect(find.text('Cancel'), findsNothing);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SftpTransferProgressCard(
              direction: SftpTransferDirection.download,
              fileName: 'archive.zip',
              fileIndex: 1,
              totalFiles: 1,
              bytesTransferred: 512 * 1024,
              totalBytes: 1024 * 1024,
              isCancelling: true,
              onCancel: () {},
            ),
          ),
        ),
      );

      expect(find.text('Cancelling archive.zip'), findsOneWidget);
      expect(find.text('Cancelling...'), findsOneWidget);
    });
  });

  group('SftpDownloadPathBar Widget Tests', () {
    testWidgets('shows prompt label when no folder is set and triggers choose callback',
        (WidgetTester tester) async {
      bool chooseTapped = false;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SftpDownloadPathBar(
              configuredDownloadDir: '',
              onChooseFolder: () => chooseTapped = true,
              onClearFolder: () {},
              onDismissLastPath: () {},
            ),
          ),
        ),
      );

      expect(find.text('Ask every time (Save As dialog)'), findsOneWidget);
      expect(find.text('Choose Folder'), findsOneWidget);
      await tester.tap(find.text('Choose Folder'));
      expect(chooseTapped, isTrue);
    });

    testWidgets('displays custom folder, last saved path, and action callbacks',
        (WidgetTester tester) async {
      bool cleared = false;
      bool copied = false;
      bool dismissed = false;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SftpDownloadPathBar(
              configuredDownloadDir: '/home/sathesh/Downloads',
              lastDownloadPath: '/home/sathesh/Downloads/server.log',
              onChooseFolder: () {},
              onClearFolder: () => cleared = true,
              onCopyLastPath: () => copied = true,
              onDismissLastPath: () => dismissed = true,
            ),
          ),
        ),
      );

      expect(find.text('/home/sathesh/Downloads'), findsOneWidget);
      expect(find.text('Change Folder'), findsOneWidget);
      expect(find.text('/home/sathesh/Downloads/server.log'), findsOneWidget);

      await tester.tap(find.byTooltip('Reset to Ask Every Time'));
      expect(cleared, isTrue);

      await tester.tap(find.byTooltip('Copy Download Path'));
      expect(copied, isTrue);

      await tester.tap(find.byTooltip('Dismiss'));
      expect(dismissed, isTrue);
    });
  });

  group('SftpDownloadDestinationDialog Widget Tests', () {
    testWidgets('allows browsing folder, editing name, and returns SftpDownloadTarget',
        (WidgetTester tester) async {
      SftpDownloadTarget? result;

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: ElevatedButton(
                onPressed: () async {
                  result = await showDialog<SftpDownloadTarget>(
                    context: context,
                    builder: (_) => SftpDownloadDestinationDialog(
                      itemName: 'server.log',
                      remotePath: '/var/log/server.log',
                      fileSizeFormatted: '1.2 MB',
                      initialDirectory: '/tmp/initial',
                      onBrowseDirectory: (_) async => '/home/sathesh/CustomDownloads',
                    ),
                  );
                },
                child: const Text('Open Dialog'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open Dialog'));
      await tester.pumpAndSettle();

      expect(find.text('Choose Download Path'), findsOneWidget);
      expect(find.text('Save to: /tmp/initial/server.log'), findsOneWidget);

      await tester.tap(find.text('Browse'));
      await tester.pumpAndSettle();
      expect(
        find.text('Save to: /home/sathesh/CustomDownloads/server.log'),
        findsOneWidget,
      );

      await tester.enterText(
        find.widgetWithText(TextField, 'server.log'),
        'prod.log',
      );
      await tester.pump();
      expect(
        find.text('Save to: /home/sathesh/CustomDownloads/prod.log'),
        findsOneWidget,
      );

      await tester.tap(find.text('Remember as default download folder'));
      await tester.pump();

      await tester.tap(find.text('Download'));
      await tester.pumpAndSettle();

      expect(result, isNotNull);
      expect(result!.directory, '/home/sathesh/CustomDownloads');
      expect(result!.fileName, 'prod.log');
      expect(result!.rememberDirectory, isTrue);
      expect(result!.fullPath, '/home/sathesh/CustomDownloads/prod.log');
    });

    testWidgets('returns null when Cancel is tapped', (WidgetTester tester) async {
      SftpDownloadTarget? result = const SftpDownloadTarget(
        directory: '/unused',
        fileName: 'unused.txt',
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: ElevatedButton(
                onPressed: () async {
                  result = await showDialog<SftpDownloadTarget>(
                    context: context,
                    builder: (_) => const SftpDownloadDestinationDialog(
                      itemName: 'data.json',
                      remotePath: '/home/user/data.json',
                      fileSizeFormatted: '2.0 KB',
                      initialDirectory: '/tmp',
                    ),
                  );
                },
                child: const Text('Open Dialog'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open Dialog'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();

      expect(result, isNull);
    });
  });
}

