import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../models/code_file.dart';

class StorageService {
  static final StorageService _i = StorageService._();
  factory StorageService() => _i;
  StorageService._();

  /// Hard cap on import size — protects against accidental 500MB imports.
  static const int maxImportBytes = 50 * 1024 * 1024; // 50 MB

  /// Max bytes read for text preview / structure analysis.
  static const int maxReadBytes = 300 * 1024; // ~300 KB

  List<CodeFile> _files = [];
  bool _loaded = false;
  Future<void>? _loadingFuture;

  List<CodeFile> get files => List.unmodifiable(_files);

  Future<Directory> get rootDir async {
    final base = await getApplicationDocumentsDirectory();
    final d = Directory(p.join(base.path, 'code_vault'));
    if (!await d.exists()) await d.create(recursive: true);
    return d;
  }

  Future<Directory> get filesDir async {
    final d = Directory(p.join((await rootDir).path, 'files'));
    if (!await d.exists()) await d.create(recursive: true);
    return d;
  }

  Future<File> get _metaFile async =>
      File(p.join((await rootDir).path, 'metadata.json'));

  Future<File> get _metaTmpFile async =>
      File(p.join((await rootDir).path, 'metadata.json.tmp'));

  Future<void> load() async {
    if (_loaded) return;
    if (_loadingFuture != null) return _loadingFuture!;
    _loadingFuture = _doLoad();
    return _loadingFuture;
  }

  Future<void> _doLoad() async {
    final meta = await _metaFile;
    if (await meta.exists()) {
      try {
        final data = jsonDecode(await meta.readAsString());
        _files = (data['files'] as List)
            .map((e) => CodeFile.fromJson(e as Map<String, dynamic>))
            .toList();
      } catch (_) {
        _files = [];
      }
    }
    _loaded = true;
    _loadingFuture = null;
  }

  /// Atomic write: write to .tmp then rename over the real file.
  Future<void> _saveMeta() async {
    final meta = await _metaFile;
    final tmp = await _metaTmpFile;
    final payload = jsonEncode({
      'files': _files.map((f) => f.toJson()).toList(),
    });
    await tmp.writeAsString(payload, flush: true);
    if (await meta.exists()) await meta.delete();
    await tmp.rename(meta.path);
  }

  Future<CodeFile> importFile(
    String sourcePath, {
    String? category,
    String? description,
  }) async {
    final source = File(sourcePath);
    if (!await source.exists()) {
      throw Exception('Source file not found');
    }
    final size = (await source.stat()).size;
    if (size > maxImportBytes) {
      throw Exception(
        'File too large (${_formatSize(size)} > ${_formatSize(maxImportBytes)})',
      );
    }

    // Streaming hash — never loads the whole file into RAM.
    final hash =
        (await sha256.bind(source.openRead()).first).toString();
    final dup = await _findDuplicateByHash(hash);
    if (dup != null) {
      throw Exception('File already imported as "${dup.name}"');
    }

    final dir = await filesDir;
    final id = const Uuid().v4();
    final ext = p.extension(sourcePath);
    final storedName = '$id$ext';
    final destFile = File(p.join(dir.path, storedName));

    // Copy first, then persist metadata; roll back on metadata failure.
    await source.copy(destFile.path);

    final f = CodeFile(
      id: id,
      name: p.basename(sourcePath),
      storedName: storedName,
      category: category,
      description: description,
      addedAt: DateTime.now(),
      contentHash: hash,
    );

    final prev = List<CodeFile>.from(_files);
    _files.insert(0, f);
    try {
      await _saveMeta();
    } catch (e) {
      _files = prev;
      try {
        if (await destFile.exists()) await destFile.delete();
      } catch (_) {}
      rethrow;
    }
    return f;
  }

  Future<CodeFile?> _findDuplicateByHash(String hash) async {
    for (final f in _files) {
      if (f.contentHash == hash) return f;
    }
    return null;
  }

  Future<void> updateFile(CodeFile f) async {
    final i = _files.indexWhere((x) => x.id == f.id);
    if (i < 0) return;
    final prev = _files[i];
    _files[i] = f;
    try {
      await _saveMeta();
    } catch (e) {
      _files[i] = prev;
      rethrow;
    }
  }

  Future<void> deleteFile(CodeFile f) async {
    final i = _files.indexWhere((x) => x.id == f.id);
    if (i < 0) return;
    final removed = _files.removeAt(i);
    final file = File(p.join((await filesDir).path, removed.storedName));
    try {
      await _saveMeta();
      if (await file.exists()) await file.delete();
    } catch (e) {
      _files.insert(i, removed);
      rethrow;
    }
  }

  Future<String> absolutePath(CodeFile f) async {
    // Defense-in-depth against path traversal in storedName.
    final name = f.storedName;
    if (name.contains('..') || name.contains('/') || name.contains(r'\')) {
      throw Exception('Invalid stored file name');
    }
    return p.join((await filesDir).path, name);
  }

  Future<String> readContent(CodeFile f, {int? maxBytes}) async {
    final limit = maxBytes ?? maxReadBytes;
    final file = File(await absolutePath(f));
    if (!await file.exists()) return '';

    final size = (await file.stat()).size;
    final raf = await file.open();
    try {
      final toRead = size <= limit ? size : limit;
      final bytes = await raf.read(toRead);
      if (_looksBinary(bytes)) return '';
      return utf8.decode(bytes, allowMalformed: true);
    } finally {
      await raf.close();
    }
  }

  /// True if the file's first bytes look binary (mostly control chars).
  Future<bool> isBinary(CodeFile f) async {
    final file = File(await absolutePath(f));
    if (!await file.exists()) return false;
    if ((await file.stat()).size == 0) return false;
    final raf = await file.open();
    try {
      final bytes = await raf.read(1024);
      return _looksBinary(bytes);
    } finally {
      await raf.close();
    }
  }

  bool _looksBinary(List<int> bytes) {
    if (bytes.isEmpty) return false;
    final sample = bytes.length > 1024 ? bytes.sublist(0, 1024) : bytes;
    var control = 0;
    for (final b in sample) {
      if (b == 0) return true; // NUL byte — definitely binary
      // Allow tab(9), LF(10), CR(13); count everything else below 32
      if (b < 32 && b != 9 && b != 10 && b != 13) control++;
    }
    return control / sample.length > 0.1;
  }

  List<String> get categories {
    final set = <String>{};
    for (final f in _files) {
      if (f.category != null && f.category!.isNotEmpty) set.add(f.category!);
    }
    return set.toList()..sort();
  }

  static String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1048576) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / 1048576).toStringAsFixed(1)} MB';
  }
}
