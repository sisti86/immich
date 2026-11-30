import 'dart:convert';
import 'dart:typed_data';

sealed class StructuredValue {
  const StructuredValue();

  String serialize();
}

final class StructuredString extends StructuredValue {
  final String value;

  const StructuredString(this.value);

  static final _printableAscii = RegExp(r'^[\x20-\x7E]*$');

  @override
  String serialize() {
    if (_printableAscii.hasMatch(value)) {
      return '"${value.replaceAll(r'\', r'\\').replaceAll('"', r'\"')}"';
    }

    final buffer = StringBuffer('%"');
    for (final byte in utf8.encode(value)) {
      final isUnreserved = byte >= 0x20 && byte <= 0x7E && byte != 0x25 && byte != 0x22;
      buffer.write(isUnreserved ? String.fromCharCode(byte) : '%${byte.toRadixString(16).padLeft(2, '0')}');
    }
    buffer.write('"');
    return buffer.toString();
  }
}

final class StructuredBoolean extends StructuredValue {
  final bool value;

  const StructuredBoolean(this.value);

  @override
  String serialize() => value ? '?1' : '?0';
}

final class StructuredBytes extends StructuredValue {
  final Uint8List value;

  const StructuredBytes(this.value);

  @override
  String serialize() => ':${base64.encode(value)}:';
}

final _keyPattern = RegExp(r'^[a-z*][a-z0-9_\-.*]*$');

String serializeStructuredDictionary(Map<String, StructuredValue> members) {
  return members.entries
      .map((entry) {
        if (!_keyPattern.hasMatch(entry.key)) {
          throw ArgumentError.value(entry.key, 'key', 'is not a valid structured field key');
        }
        return '${entry.key}=${entry.value.serialize()}';
      })
      .join(', ');
}

Map<String, int> parseStructuredIntegerDictionary(String input) {
  final result = <String, int>{};
  for (final member in input.split(',')) {
    final separator = member.indexOf('=');
    if (separator <= 0) {
      continue;
    }
    final key = member.substring(0, separator).trim();
    final value = member.substring(separator + 1).split(';').first.trim();
    if (_keyPattern.hasMatch(key) && _integerPattern.hasMatch(value)) {
      result[key] = int.parse(value);
    }
  }
  return result;
}

final _integerPattern = RegExp(r'^-?\d{1,15}$');
