import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:dartssh2/dartssh2.dart';

import '../models/host_model.dart';
import '../models/ssh_key_model.dart';

typedef SftpProgressCallback = void Function(int bytesSent, int totalBytes);

class SftpTransferCancelledException implements Exception {
  final String message;

  const SftpTransferCancelledException([this.message = 'Transfer cancelled']);

  @override
  String toString() => message;
}

class SftpTransferCancelToken {
  bool _isCancelled = false;
  bool get isCancelled => _isCancelled;

  final List<VoidCallback> _listeners = [];

  void addListener(VoidCallback listener) {
    if (_isCancelled) {
      listener();
    } else {
      _listeners.add(listener);
    }
  }

  void removeListener(VoidCallback listener) {
    _listeners.remove(listener);
  }

  void cancel() {
    if (_isCancelled) return;
    _isCancelled = true;
    for (final listener in List<VoidCallback>.from(_listeners)) {
      listener();
    }
    _listeners.clear();
  }
}

class SftpItem {
  final String name;
  final String path;
  final bool isDirectory;
  final int size;
  final DateTime modifiedTime;
  final String permissions;

  SftpItem({
    required this.name,
    required this.path,
    required this.isDirectory,
    required this.size,
    required this.modifiedTime,
    required this.permissions,
  });

  String get formattedSize {
    if (isDirectory) return '--';
    return SftpService.formatBytes(size);
  }

  String get extension {
    if (isDirectory) return '';
    final dot = name.lastIndexOf('.');
    if (dot != -1 && dot < name.length - 1) {
      return name.substring(dot + 1).toLowerCase();
    }
    return '';
  }
}

class SimulatedFileEntry {
  String path;
  String name;
  bool isDirectory;
  int size;
  DateTime modifiedTime;
  String permissions;
  Uint8List content;

  SimulatedFileEntry({
    required this.path,
    required this.name,
    required this.isDirectory,
    required this.size,
    required this.modifiedTime,
    required this.permissions,
    required this.content,
  });
}

class SftpService {
  static final Map<String, SSHClient> _clientCache = {};
  static final Map<String, SftpClient> _sftpCache = {};

  // Simulated Virtual Filesystem for offline/demo/mock hosts
  static final Map<String, SimulatedFileEntry> _virtualFs = {};
  static bool _virtualFsInitialized = false;

  static void _ensureVirtualFs() {
    if (_virtualFsInitialized) return;
    _virtualFsInitialized = true;
    final now = DateTime.now();

    void addDir(String p) {
      final n = p == '/' ? '/' : p.split('/').last;
      _virtualFs[p] = SimulatedFileEntry(
        path: p,
        name: n,
        isDirectory: true,
        size: 4096,
        modifiedTime: now,
        permissions: 'rwxr-xr-x',
        content: Uint8List(0),
      );
    }

    void addFile(String p, String text, {String perms = 'rw-r--r--'}) {
      final n = p.split('/').last;
      final bytes = Uint8List.fromList(utf8.encode(text));
      _virtualFs[p] = SimulatedFileEntry(
        path: p,
        name: n,
        isDirectory: false,
        size: bytes.length,
        modifiedTime: now,
        permissions: perms,
        content: bytes,
      );
    }

    // Standard directories
    addDir('/');
    addDir('/bin');
    addDir('/etc');
    addDir('/etc/nginx');
    addDir('/home');
    addDir('/home/user');
    addDir('/home/user/.ssh');
    addDir('/home/user/app');
    addDir('/home/user/logs');
    addDir('/var');
    addDir('/var/log');
    addDir('/usr');
    addDir('/opt');

    // Sample files
    addFile(
      '/home/user/app/docker-compose.yml',
      '''version: '3.8'
services:
  app:
    image: node:20-alpine
    restart: always
    ports:
      - "3000:3000"
    environment:
      - NODE_ENV=production
  redis:
    image: redis:7-alpine
    restart: always
''',
    );

    addFile(
      '/home/user/app/package.json',
      '''{
  "name": "phoenix-backend",
  "version": "1.0.0",
  "main": "server.js",
  "scripts": {
    "start": "node server.js"
  }
}''',
    );

    addFile(
      '/home/user/app/production.env',
      '''PORT=3000
DATABASE_URL=postgres://user:password@localhost:5432/phoenix
JWT_SECRET=supersecretkey123
''',
      perms: 'rw-------',
    );

    addFile(
      '/home/user/deploy.sh',
      '''#!/usr/bin/env bash
set -e
echo "Starting Phoenix Deployment..."
git pull origin main
docker compose up -d --build
echo "Deployment completed successfully!"
''',
      perms: 'rwxr-xr-x',
    );

    addFile(
      '/home/user/config.json',
      '''{
  "server": "phoenix.term",
  "debug": false,
  "maxConnections": 50,
  "timeout": 30
}''',
    );

    addFile(
      '/home/user/.bashrc',
      '''# ~/.bashrc
export PATH=\$PATH:/usr/local/bin
alias ll='ls -la'
alias phoenix='echo "Phoenix Terminal Ready"'
''',
    );

    addFile(
      '/etc/nginx/nginx.conf',
      '''events {
    worker_connections 1024;
}
http {
    server {
        listen 80;
        server_name localhost;
        location / {
            proxy_pass http://127.0.0.1:3000;
        }
    }
}''',
    );
  }

  /// Get or create an authenticated SFTP client for the given host
  static Future<SftpClient> getClient({
    required HostModel host,
    List<SSHKeyModel> availableKeys = const [],
    SSHClient? existingClient,
  }) async {
    // Evict stale cached clients whose SSH connection has closed
    final cachedClient = _clientCache[host.id];
    if (cachedClient != null && cachedClient.isClosed) {
      disconnect(host.id);
    }

    // 1. If an existing live SSH client was passed in (e.g. from an active terminal session)
    if (existingClient != null && !existingClient.isClosed) {
      if (_sftpCache.containsKey(host.id)) {
        return _sftpCache[host.id]!;
      }
      final sftp = await existingClient.sftp();
      _sftpCache[host.id] = sftp;
      return sftp;
    }

    // 2. Check if we already have an active cached SFTP client
    if (_sftpCache.containsKey(host.id)) {
      return _sftpCache[host.id]!;
    }

    // 3. Establish TCP Socket connection
    final socket = await SSHSocket.connect(
      host.hostname,
      host.port,
      timeout: const Duration(seconds: 10),
    );

    // Prepare identities / keys if assigned
    List<SSHKeyPair> identities = [];
    if (host.keyId != null) {
      final keyModel = availableKeys.firstWhere(
        (k) => k.id == host.keyId,
        orElse: () => SSHKeyModel(
          id: '',
          name: '',
          publicKey: '',
          privateKey: '',
          createdAt: DateTime.now(),
        ),
      );

      if (keyModel.privateKey.isNotEmpty) {
        try {
          final parsed = SSHKeyPair.fromPem(
            keyModel.privateKey,
            host.passphrase.isNotEmpty ? host.passphrase : null,
          );
          identities.addAll(parsed);
        } catch (e) {
          debugPrint('Failed to parse key for SFTP: $e');
        }
      }
    }

    final client = SSHClient(
      socket,
      username: host.username,
      onPasswordRequest: () => host.password,
      identities: identities.isNotEmpty ? identities : null,
    );

    await client.authenticated;
    _clientCache[host.id] = client;

    final sftp = await client.sftp();
    _sftpCache[host.id] = sftp;
    return sftp;
  }

  /// Determine the default home directory on the remote server
  static Future<String> getInitialDirectory({
    SftpClient? sftp,
    required HostModel host,
    bool isSimulated = false,
  }) async {
    if (!isSimulated && sftp != null) {
      try {
        final abs = await sftp.absolute('.');
        if (abs.isNotEmpty && abs != '.') {
          return abs;
        }
      } catch (_) {}
    }

    if (host.username == 'root') return '/root';
    return '/home/${host.username}';
  }

  /// List remote files and folders at [remotePath]
  static Future<List<SftpItem>> listDirectory({
    SftpClient? sftp,
    required String remotePath,
    bool isSimulated = false,
  }) async {
    if (!isSimulated && sftp != null) {
      final names = await sftp.listdir(remotePath);
      final List<SftpItem> items = [];

      for (final entry in names) {
        if (entry.filename == '.' || entry.filename == '..') continue;
        final isDir = entry.attr.isDirectory;
        final fullPath = remotePath == '/'
            ? '/${entry.filename}'
            : remotePath.endsWith('/')
                ? '$remotePath${entry.filename}'
                : '$remotePath/${entry.filename}';

        items.add(
          SftpItem(
            name: entry.filename,
            path: fullPath,
            isDirectory: isDir,
            size: entry.attr.size ?? 0,
            modifiedTime: entry.attr.modifyTime != null
                ? DateTime.fromMillisecondsSinceEpoch(
                    entry.attr.modifyTime! * 1000)
                : DateTime.now(),
            permissions: isDir ? 'rwxr-xr-x' : 'rw-r--r--',
          ),
        );
      }

      // Sort: directories first, then alphabetical
      items.sort((a, b) {
        if (a.isDirectory && !b.isDirectory) return -1;
        if (!a.isDirectory && b.isDirectory) return 1;
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });

      return items;
    }

    // Simulated filesystem logic
    _ensureVirtualFs();
    final normalized = remotePath.endsWith('/') && remotePath.length > 1
        ? remotePath.substring(0, remotePath.length - 1)
        : remotePath;

    final List<SftpItem> items = [];
    for (final entry in _virtualFs.values) {
      if (entry.path == normalized || entry.path == '/') continue;

      final lastSlash = entry.path.lastIndexOf('/');
      final parent = lastSlash <= 0 ? '/' : entry.path.substring(0, lastSlash);

      if (parent == normalized) {
        items.add(
          SftpItem(
            name: entry.name,
            path: entry.path,
            isDirectory: entry.isDirectory,
            size: entry.size,
            modifiedTime: entry.modifiedTime,
            permissions: entry.permissions,
          ),
        );
      }
    }

    items.sort((a, b) {
      if (a.isDirectory && !b.isDirectory) return -1;
      if (!a.isDirectory && b.isDirectory) return 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });

    return items;
  }

  /// Delay between chunks in simulated transfers when reporting progress,
  /// allowing the UI to render progress frames and accept Cancel taps.
  static Duration simulatedChunkDelay = const Duration(milliseconds: 16);

  static Future<T> _raceWithCancel<T>(
    Future<T> future,
    SftpTransferCancelToken? cancelToken, {
    Future<void> Function(T value)? onCancelledResult,
  }) async {
    if (cancelToken == null) return future;
    if (cancelToken.isCancelled) {
      unawaited(
        future.then((value) async {
          if (onCancelledResult != null) {
            await onCancelledResult(value);
          }
        }).catchError((_) {}),
      );
      throw const SftpTransferCancelledException();
    }

    final completer = Completer<T>();
    void handleCancel() {
      if (!completer.isCompleted) {
        completer.completeError(const SftpTransferCancelledException());
      }
    }

    cancelToken.addListener(handleCancel);
    unawaited(
      future.then(
        (value) async {
          if (cancelToken.isCancelled || completer.isCompleted) {
            if (onCancelledResult != null) {
              try {
                await onCancelledResult(value);
              } catch (_) {}
            }
            return;
          }
          completer.complete(value);
        },
        onError: (Object error, StackTrace stackTrace) {
          if (!completer.isCompleted) {
            if (cancelToken.isCancelled) {
              completer.completeError(const SftpTransferCancelledException());
            } else {
              completer.completeError(error, stackTrace);
            }
          }
        },
      ),
    );

    try {
      return await completer.future;
    } finally {
      cancelToken.removeListener(handleCancel);
    }
  }

  static Future<Uint8List> _readCancellableStream(
    Stream<Uint8List> stream, {
    SftpTransferCancelToken? cancelToken,
    VoidCallback? onCancelClose,
    void Function(int bytesRead)? onChunkBytes,
    FutureOr<void> Function(Uint8List chunk)? onChunk,
    Duration chunkDelay = Duration.zero,
    bool yieldPeriodically = false,
  }) async {
    if (cancelToken?.isCancelled == true) {
      throw const SftpTransferCancelledException();
    }

    final completer = Completer<Uint8List>();
    final builder = onChunk == null ? BytesBuilder(copy: false) : null;
    int received = 0;
    final yieldWatch = yieldPeriodically ? (Stopwatch()..start()) : null;
    Future<void>? pendingWork;
    late final StreamSubscription<Uint8List> sub;

    void handleCancel() {
      if (completer.isCompleted) return;
      unawaited(sub.cancel().catchError((_) {}));
      onCancelClose?.call();
      completer.completeError(const SftpTransferCancelledException());
    }

    sub = stream.listen(
      (chunk) {
        if (cancelToken?.isCancelled == true) {
          handleCancel();
          return;
        }
        received += chunk.length;

        final shouldYield = yieldWatch != null &&
            yieldWatch.elapsedMilliseconds >= 16;
        final needsAsyncStep =
            onChunk != null || chunkDelay > Duration.zero || shouldYield;

        if (!needsAsyncStep) {
          builder?.add(chunk);
          onChunkBytes?.call(received);
          return;
        }

        sub.pause();
        pendingWork = () async {
          try {
            if (onChunk != null) {
              await onChunk(chunk);
            } else {
              builder?.add(chunk);
            }
            if (cancelToken?.isCancelled == true) {
              handleCancel();
              return;
            }
            onChunkBytes?.call(received);

            if (chunkDelay > Duration.zero) {
              await Future<void>.delayed(chunkDelay);
            } else if (shouldYield) {
              await Future<void>.delayed(const Duration(milliseconds: 1));
              yieldWatch.reset();
            }

            if (!completer.isCompleted && cancelToken?.isCancelled != true) {
              sub.resume();
            }
          } catch (error, stackTrace) {
            if (!completer.isCompleted) {
              unawaited(sub.cancel().catchError((_) {}));
              completer.completeError(error, stackTrace);
            }
          }
        }();
      },
      onError: (Object error, StackTrace stackTrace) {
        if (completer.isCompleted) return;
        if (cancelToken?.isCancelled == true) {
          completer.completeError(const SftpTransferCancelledException());
        } else {
          completer.completeError(error, stackTrace);
        }
      },
      onDone: () async {
        if (pendingWork != null) {
          try {
            await pendingWork;
          } catch (_) {}
        }
        if (completer.isCompleted) return;
        if (cancelToken?.isCancelled == true) {
          completer.completeError(const SftpTransferCancelledException());
        } else {
          completer.complete(builder?.takeBytes() ?? Uint8List(0));
        }
      },
      cancelOnError: true,
    );

    cancelToken?.addListener(handleCancel);

    try {
      return await completer.future;
    } finally {
      cancelToken?.removeListener(handleCancel);
    }
  }

  /// Read the full contents of a file, optionally reporting download progress,
  /// streaming chunks to [onChunk], and supporting cancellation via [cancelToken].
  static Future<Uint8List> readFile({
    SftpClient? sftp,
    required String remotePath,
    bool isSimulated = false,
    int? expectedSize,
    SftpProgressCallback? onProgress,
    FutureOr<void> Function(Uint8List chunk)? onChunk,
    SftpTransferCancelToken? cancelToken,
  }) async {
    if (cancelToken?.isCancelled == true) {
      throw const SftpTransferCancelledException();
    }

    if (!isSimulated && sftp != null) {
      final file = await _raceWithCancel(
        sftp.open(remotePath, mode: SftpFileOpenMode.read),
        cancelToken,
        onCancelledResult: (opened) => opened.close(),
      );
      bool closed = false;
      Future<void> closeFileOnce() async {
        if (closed) return;
        closed = true;
        await file.close();
      }

      try {
        if (onProgress == null && onChunk == null && cancelToken == null) {
          return await file.readBytes();
        }

        int totalBytes = expectedSize ?? 0;
        if (totalBytes <= 0) {
          try {
            final attrs = await _raceWithCancel(file.stat(), cancelToken);
            totalBytes = attrs.size ?? 0;
          } catch (e) {
            if (e is SftpTransferCancelledException) rethrow;
          }
        }

        onProgress?.call(0, totalBytes);
        int transferredBytes = 0;
        final result = await _readCancellableStream(
          file.read(
            length: totalBytes > 0 ? totalBytes : null,
            chunkSize: 32 * 1024,
            maxPendingRequests: 4,
          ),
          cancelToken: cancelToken,
          onCancelClose: () => unawaited(closeFileOnce().catchError((_) {})),
          onChunk: onChunk,
          yieldPeriodically: true,
          onChunkBytes: (bytesRead) {
            transferredBytes = bytesRead;
            if (onProgress == null) return;
            final effectiveTotal = totalBytes > 0 ? totalBytes : 0;
            final reported =
                effectiveTotal > 0 && bytesRead > effectiveTotal
                    ? effectiveTotal
                    : bytesRead;
            onProgress(reported, effectiveTotal);
          },
        );

        final finalCount =
            onChunk != null ? transferredBytes : result.length;
        final finalTotal = totalBytes > 0 ? totalBytes : finalCount;
        onProgress?.call(finalCount, finalTotal);
        return result;
      } finally {
        if (cancelToken?.isCancelled == true) {
          unawaited(closeFileOnce().catchError((_) {}));
        } else {
          await closeFileOnce();
        }
      }
    }

    _ensureVirtualFs();
    final entry = _virtualFs[remotePath];
    if (entry != null && !entry.isDirectory) {
      if (onProgress == null && onChunk == null && cancelToken == null) {
        return entry.content;
      }
      final totalBytes = entry.content.length;
      onProgress?.call(0, totalBytes);
      final result = await _readCancellableStream(
        _chunkBytes(entry.content),
        cancelToken: cancelToken,
        onChunk: onChunk,
        chunkDelay: onProgress != null ? simulatedChunkDelay : Duration.zero,
        onChunkBytes: onProgress == null
            ? null
            : (readSoFar) {
                onProgress(
                  readSoFar > totalBytes ? totalBytes : readSoFar,
                  totalBytes,
                );
              },
      );
      onProgress?.call(totalBytes, totalBytes);
      return result;
    }
    throw Exception('File not found: $remotePath');
  }

  /// Format a byte count into a human-readable size string.
  static String formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
  }

  static Stream<Uint8List> _chunkBytes(
    Uint8List bytes, {
    int chunkSize = 32 * 1024,
  }) async* {
    if (bytes.isEmpty) return;
    for (int offset = 0; offset < bytes.length; offset += chunkSize) {
      final end = (offset + chunkSize < bytes.length)
          ? offset + chunkSize
          : bytes.length;
      yield Uint8List.sublistView(bytes, offset, end);
    }
  }

  /// Write contents to a file (creates or overwrites), optionally reporting progress
  /// and supporting cancellation via [cancelToken].
  static Future<void> writeFile({
    SftpClient? sftp,
    required String remotePath,
    required Uint8List bytes,
    bool isSimulated = false,
    SftpProgressCallback? onProgress,
    SftpTransferCancelToken? cancelToken,
  }) async {
    await uploadStream(
      sftp: sftp,
      remotePath: remotePath,
      stream: _chunkBytes(bytes),
      totalBytes: bytes.length,
      isSimulated: isSimulated,
      onProgress: onProgress,
      cancelToken: cancelToken,
    );
  }

  /// Upload a byte stream to [remotePath] while reporting transfer progress
  /// and supporting cancellation via [cancelToken].
  static Future<void> uploadStream({
    SftpClient? sftp,
    required String remotePath,
    required Stream<Uint8List> stream,
    required int totalBytes,
    bool isSimulated = false,
    SftpProgressCallback? onProgress,
    SftpTransferCancelToken? cancelToken,
  }) async {
    if (cancelToken?.isCancelled == true) {
      throw const SftpTransferCancelledException();
    }

    onProgress?.call(0, totalBytes);

    if (!isSimulated && sftp != null) {
      final file = await _raceWithCancel(
        sftp.open(
          remotePath,
          mode: SftpFileOpenMode.create |
              SftpFileOpenMode.write |
              SftpFileOpenMode.truncate,
        ),
        cancelToken,
        onCancelledResult: (opened) => opened.close(),
      );
      bool closed = false;
      Future<void> closeFileOnce() async {
        if (closed) return;
        closed = true;
        await file.close();
      }

      Future<void> writeCancellable(Stream<Uint8List> source, int total) async {
        if (cancelToken?.isCancelled == true) {
          throw const SftpTransferCancelledException();
        }

        final writer = file.write(
          source,
          chunkSize: 32 * 1024,
          maxPendingRequests: 4,
          onProgress: (written) {
            if (cancelToken?.isCancelled == true) return;
            final clamped = written > total ? total : written;
            onProgress?.call(clamped, total);
          },
        );

        if (cancelToken == null) {
          await writer.done;
        } else {
          final cancelCompleter = Completer<void>();
          void handleCancel() {
            if (!cancelCompleter.isCompleted) {
              cancelCompleter.completeError(
                const SftpTransferCancelledException(),
              );
            }
            unawaited(writer.abort().catchError((_) {}));
            unawaited(closeFileOnce().catchError((_) {}));
          }

          cancelToken.addListener(handleCancel);
          try {
            unawaited(writer.done.catchError((_) {}));
            await Future.any([writer.done, cancelCompleter.future]);
          } finally {
            cancelToken.removeListener(handleCancel);
          }
        }

        if (cancelToken?.isCancelled == true) {
          throw const SftpTransferCancelledException();
        }
        onProgress?.call(total, total);
      }

      try {
        if (totalBytes <= 0) {
          final collected = await _readCancellableStream(
            stream,
            cancelToken: cancelToken,
            onCancelClose: () => unawaited(closeFileOnce().catchError((_) {})),
          );
          if (collected.isEmpty) {
            await file.writeBytes(Uint8List(0));
            onProgress?.call(0, 0);
          } else {
            await writeCancellable(_chunkBytes(collected), collected.length);
          }
        } else {
          await writeCancellable(stream, totalBytes);
        }
      } finally {
        if (cancelToken?.isCancelled == true) {
          unawaited(closeFileOnce().catchError((_) {}));
        } else {
          await closeFileOnce();
        }
      }
      return;
    }

    _ensureVirtualFs();
    final bytes = await _readCancellableStream(
      stream,
      cancelToken: cancelToken,
      chunkDelay: onProgress != null ? simulatedChunkDelay : Duration.zero,
      onChunkBytes: onProgress == null
          ? null
          : (received) {
              final effectiveTotal = totalBytes > 0 ? totalBytes : received;
              onProgress(
                received > effectiveTotal ? effectiveTotal : received,
                effectiveTotal,
              );
            },
    );

    final name = remotePath.split('/').last;
    _virtualFs[remotePath] = SimulatedFileEntry(
      path: remotePath,
      name: name,
      isDirectory: false,
      size: bytes.length,
      modifiedTime: DateTime.now(),
      permissions: 'rw-r--r--',
      content: bytes,
    );
    onProgress?.call(bytes.length, bytes.length);
  }

  /// Create a new directory
  static Future<void> createDirectory({
    SftpClient? sftp,
    required String path,
    bool isSimulated = false,
  }) async {
    if (!isSimulated && sftp != null) {
      await sftp.mkdir(path);
      return;
    }

    _ensureVirtualFs();
    final name = path.split('/').last;
    _virtualFs[path] = SimulatedFileEntry(
      path: path,
      name: name,
      isDirectory: true,
      size: 4096,
      modifiedTime: DateTime.now(),
      permissions: 'rwxr-xr-x',
      content: Uint8List(0),
    );
  }

  /// Delete a file or directory (recursively if folder)
  static Future<void> deleteItem({
    SftpClient? sftp,
    required SftpItem item,
    bool isSimulated = false,
  }) async {
    if (!isSimulated && sftp != null) {
      if (item.isDirectory) {
        await _deleteDirectoryRecursive(sftp, item.path);
      } else {
        await sftp.remove(item.path);
      }
      return;
    }

    _ensureVirtualFs();
    if (item.isDirectory) {
      _virtualFs.removeWhere((p, _) => p == item.path || p.startsWith('${item.path}/'));
    } else {
      _virtualFs.remove(item.path);
    }
  }

  static Future<void> _deleteDirectoryRecursive(
    SftpClient sftp,
    String dirPath,
  ) async {
    try {
      final entries = await sftp.listdir(dirPath);
      for (final entry in entries) {
        if (entry.filename == '.' || entry.filename == '..') continue;
        final childPath = dirPath == '/'
            ? '/${entry.filename}'
            : dirPath.endsWith('/')
                ? '$dirPath${entry.filename}'
                : '$dirPath/${entry.filename}';
        if (entry.attr.isDirectory) {
          await _deleteDirectoryRecursive(sftp, childPath);
        } else {
          await sftp.remove(childPath);
        }
      }
    } catch (_) {}
    await sftp.rmdir(dirPath);
  }

  /// Rename or move a file/directory
  static Future<void> rename({
    SftpClient? sftp,
    required String oldPath,
    required String newPath,
    bool isSimulated = false,
  }) async {
    if (!isSimulated && sftp != null) {
      await sftp.rename(oldPath, newPath);
      return;
    }

    _ensureVirtualFs();
    final item = _virtualFs.remove(oldPath);
    if (item != null) {
      final newName = newPath.split('/').last;
      item.path = newPath;
      item.name = newName;
      _virtualFs[newPath] = item;
    }
  }

  /// Disconnect and release resources for a specific host
  static void disconnect(String hostId) {
    try {
      _sftpCache[hostId]?.close();
    } catch (_) {}
    _sftpCache.remove(hostId);

    try {
      _clientCache[hostId]?.close();
    } catch (_) {}
    _clientCache.remove(hostId);
  }

  /// Disconnect all active SFTP sessions
  static void closeAll() {
    for (final sftp in _sftpCache.values) {
      try {
        sftp.close();
      } catch (_) {}
    }
    _sftpCache.clear();

    for (final client in _clientCache.values) {
      try {
        client.close();
      } catch (_) {}
    }
    _clientCache.clear();
  }
}
