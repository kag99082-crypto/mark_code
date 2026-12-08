class CodeFile {
  final String id;
  final String name;        // original filename
  final String storedName;  // uuid.ext in app storage
  final String? category;
  final String? description;
  final String? structure;
  final DateTime addedAt;
  final String? contentHash; // sha256 of file bytes (for dedup)

  CodeFile({
    required this.id,
    required this.name,
    required this.storedName,
    this.category,
    this.description,
    this.structure,
    required this.addedAt,
    this.contentHash,
  });

  String get extension {
    final parts = name.split('.');
    return parts.length > 1 ? parts.last.toLowerCase() : '';
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'storedName': storedName,
    'category': category,
    'description': description,
    'structure': structure,
    'addedAt': addedAt.toIso8601String(),
    'contentHash': contentHash,
  };

  factory CodeFile.fromJson(Map<String, dynamic> j) {
    final stored = (j['storedName'] as String?) ?? '';
    // Defense-in-depth: refuse any storedName that could escape the files dir
    if (stored.isEmpty ||
        stored.contains('..') ||
        stored.contains('/') ||
        stored.contains(r'\')) {
      throw const FormatException('Invalid storedName in metadata');
    }
    return CodeFile(
      id: j['id'] as String,
      name: j['name'] as String,
      storedName: stored,
      category: j['category'] as String?,
      description: j['description'] as String?,
      structure: j['structure'] as String?,
      addedAt: DateTime.parse(j['addedAt'] as String),
      contentHash: j['contentHash'] as String?,
    );
  }
}
