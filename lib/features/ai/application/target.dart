import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../foundation/ids.dart';

/// The app projects the focused SSH pane; a turn freezes it when sending.
final agentFocusedHostProvider = Provider<HostId?>((_) => null);

/// Pastes code from a reply at the focused terminal's prompt without Enter; null while no terminal is focused.
final agentTerminalFillProvider = Provider<Future<void> Function(String text)?>((_) => null);
