import 'package:flutter/material.dart';

import '../../../design/dialog.dart';
import '../../../design/privacy.dart';
import '../../../design/theme.dart';
import '../../../l10n/app_localizations.dart';
import '../../../platform/data_location.dart';

String dataMoveErrorText(AppLocalizations l, DataMoveError error) => switch (error.code) {
  DataMoveErrorCode.conflict => l.dataMoveConflict(error.detail),
  DataMoveErrorCode.copyFailed => l.dataMoveCopyFailed,
  DataMoveErrorCode.verifyFailed => l.dataMoveVerifyFailed,
  DataMoveErrorCode.unavailable => l.dataMoveUnavailable,
};

/// The folder that would hold the data, and the one action that choice allows.
class DataFolderDialog extends StatelessWidget {
  const DataFolderDialog(this.target, {super.key, required this.chosen});

  final DataTarget target;
  final String chosen;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final target = this.target;
    return AppDialog(
      width: 480,
      title: Text(l.dataDir),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          PrivacyRevealText(
            target is DataTargetOk ? target.path : chosen,
            selectable: true,
            eyeButtonKey: const ValueKey('data-folder-reveal'),
          ),
          if (target case DataTargetRejected(:final problem)) ...[
            const SizedBox(height: Space.sm),
            Text(switch (problem) {
              DataTargetProblem.same => l.dataDirSame,
              DataTargetProblem.nested => l.dataDirNested,
              DataTargetProblem.notWritable => l.dataDirNotWritable,
            }, style: TextStyle(color: theme.colorScheme.error)),
          ],
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(false), child: Text(l.cancel)),
        if (target is DataTargetOk)
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(target.existing ? l.dataDirSwitch : l.dataDirMove),
          ),
      ],
    );
  }
}
