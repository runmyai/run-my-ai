/// A passage the user quoted from one of the model's replies ("Ask about this"), with the user's own comment about
/// it. In the message box it is a row above the typed text; sent, it travels with the message: the model reads it as
/// a labelled block before the message, and the chat file keeps it so the message shows it again.
class QuoteRow {
  const QuoteRow({
    required this.quote,
    required this.source,
    this.comment = '',
    this.node,
    this.from,
    this.to,
    this.saved = false,
  });

  /// The quoted words.
  final String quote;

  /// Which reply they are from, as the model is told (see `quoteSource`).
  final String source;

  /// What the user says about them (may be empty).
  final String comment;

  /// The reply's number in its chat, and where in that reply's text the quoted words stand ([from] to [to]): what
  /// hovering or clicking the row finds again. Null when not known.
  final int? node, from, to;

  /// In the message box: the row is shown compact (its comment written) instead of with its field open. Not kept
  /// anywhere: a row read back is saved.
  final bool saved;

  QuoteRow copyWith({String? comment, bool? saved}) => QuoteRow(
    quote: quote,
    source: source,
    comment: comment ?? this.comment,
    node: node,
    from: from,
    to: to,
    saved: saved ?? this.saved,
  );

  Map<String, Object?> toJson() => {
    'quote': quote,
    'source': source,
    if (comment.isNotEmpty) 'comment': comment,
    'node': ?node,
    'from': ?from,
    'to': ?to,
  };

  /// Null when [json] is not a row (a hand-edited file).
  static QuoteRow? fromJson(Object? json) {
    if (json is! Map || json['quote'] is! String || json['source'] is! String) return null;
    int? number(Object? v) => v is int ? v : null;
    return QuoteRow(
      quote: json['quote'] as String,
      source: json['source'] as String,
      comment: json['comment'] is String ? json['comment'] as String : '',
      node: number(json['node']),
      from: number(json['from']),
      to: number(json['to']),
      saved: true,
    );
  }

  /// What the model reads for this row: the words quoted, where they are from, and the comment if there is one.
  String get block {
    final quoted = quote.trimRight().split('\n').map((l) => '> $l').join('\n');
    return [
      'Quoted passage, $source:',
      quoted,
      if (comment.trim().isNotEmpty) 'My comment: ${comment.trim()}',
    ].join('\n');
  }
}

List<QuoteRow> quoteRowsFromJson(Object? json) => [
  for (final r in json as List? ?? const []) ?QuoteRow.fromJson(r),
];

/// [text] as the model reads it: each of [rows] as its own block, then the message (a message of rows alone is the
/// blocks alone). Blocks are separated by a blank line.
String withRows(List<QuoteRow> rows, String text) =>
    [for (final r in rows) r.block, if (text.isNotEmpty) text].join('\n\n');

/// The message the user typed, from [sent] (what [withRows] made of it): without the blocks of [rows]. Text that
/// does not start with them is returned as it is.
String withoutRows(List<QuoteRow> rows, String sent) {
  if (rows.isEmpty) return sent;
  final blocks = withRows(rows, '');
  if (sent == blocks) return '';
  return sent.startsWith('$blocks\n\n') ? sent.substring(blocks.length + 2) : sent;
}
