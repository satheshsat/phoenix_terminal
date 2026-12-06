import 'dart:typed_data';

Future<String> getExecutableStoragePath(String fileName) async {
  return 'Browser LocalStorage ($fileName)';
}

Future<String?> readTextFile(String path) async => null;

Future<void> writeTextFile(String path, String content) async {}

String joinPath(String directoryPath, String fileName) {
  if (directoryPath.endsWith('/')) return '$directoryPath$fileName';
  return '$directoryPath/$fileName';
}

Future<String?> getDefaultDownloadsDirectory() async => null;

abstract class BinaryFileWriter {
  String get targetPath;
  Future<void> addChunk(Uint8List chunk);
  Future<String> commit();
  Future<void> abort();
}

Future<BinaryFileWriter?> openBinaryFileWriter(
  String directoryPath,
  String fileName,
) async =>
    null;

Future<String?> writeBinaryFile(
  String directoryPath,
  String fileName,
  Uint8List bytes,
) async =>
    null;
