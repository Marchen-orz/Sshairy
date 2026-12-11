import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/features/ai/domain/diagnostic_compare.dart';

Map<String, Object?> _system({String kernel = '6.8.0', int available = 512, double uptime = 1000}) => {
  'supported': true,
  'system': 'Linux',
  'kernel': kernel,
  'architecture': 'x86_64',
  'load': [0.1, 0.2, 0.3],
  'uptimeSeconds': uptime,
  'memory': {'totalKib': 1024, 'availableKib': available, 'swapTotalKib': 64, 'swapFreeKib': 32},
  'status': 'ok',
};

void main() {
  test('only differing text, numbers 10% apart and missing items are listed', () {
    final result = compareDiagnostics('systemSummary', 'a', {
      'a': _system(),
      'b': _system(available: 530, uptime: 1050),
      'c': _system(kernel: '5.15.0', available: 100),
    });
    expect(result['comparable'], isTrue);
    final fields = {
      for (final difference in result['differences'] as List) (difference as Map)['field']: difference['others'],
    };
    expect(fields.keys, containsAll(['kernel', 'memory.availableKib', 'memory.availablePercent']));
    expect(fields.keys, isNot(contains('uptimeSeconds')), reason: 'within 10%');
    expect(fields['kernel'], {'b': '6.8.0', 'c': '5.15.0'});
  });

  test('mounts compare by path and a missing mount is called out', () {
    Map<String, Object?> storage(List<Map<String, Object?>> filesystems) => {'filesystems': filesystems};
    final root = {'mount': '/', 'filesystemType': 'ext4', 'totalKib': 1000, 'usedKib': 500, 'availableKib': 500};
    final result = compareDiagnostics('storageCapacity', 'a', {
      'a': storage([
        root,
        {'mount': '/data', 'filesystemType': 'xfs', 'totalKib': 1000, 'usedKib': 100, 'availableKib': 900},
      ]),
      'b': storage([
        {...root, 'usedKib': 900, 'availableKib': 100},
      ]),
    });
    final fields = {for (final difference in result['differences'] as List) (difference as Map)['field']};
    expect(fields, containsAll(['mount:/.usedPercent', 'mount:/data.filesystemType']));
  });

  test('different systems or architectures are marked as not comparable', () {
    final arm = {..._system(), 'architecture': 'aarch64'};
    expect(compareDiagnostics('systemSummary', 'a', {'a': _system(), 'b': arm})['comparable'], isFalse);
  });
}
