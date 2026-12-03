import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/design/format.dart';
import 'package:sshairy/features/files/domain/json_format.dart';

void main() {
  test('file sizes use B, KB, MB and GB with one decimal above bytes', () {
    expect(formatFileSize(0), '0 B');
    expect(formatFileSize(999), '999 B');
    expect(formatFileSize(1024), '1.0 KB');
    expect(formatFileSize(1536), '1.5 KB');
    expect(formatFileSize(512 * 1024), '512.0 KB');
    expect(formatFileSize(1024 * 1024), '1.0 MB');
    expect(formatFileSize(1024 * 1024 * 1024), '1.0 GB');
  });

  test('JSON formatting preserves duplicate keys, numeric spelling and string escapes', () {
    const source = r'{"id":9007199254740993,"id":1e+10,"text":"a\u4e2d,[{}]:\"","empty":[]}';
    const expected = r'''{
  "id": 9007199254740993,
  "id": 1e+10,
  "text": "a\u4e2d,[{}]:\"",
  "empty": []
}''';
    expect(formatEditorJson(source, maxLength: 1000), expected);
    expect(formatEditorJson(source, maxLength: source.length), isNull);
    expect(() => formatEditorJson('{"id":}', maxLength: 1000), throwsFormatException);
  });
}
