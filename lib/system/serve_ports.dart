import 'dart:io';

/// Runs a program and gives back how it ended (Process.run's shape).
typedef RunProgram = Future<ProcessResult> Function(String executable, List<String> arguments);

/// How a request for admin rights ended: allowed, declined at the system's password prompt, or ended by the system
/// without asking (no password prompt can be shown in this session, or this account may not do it).
enum AdminAnswer { allowed, declined, notAsked }

/// What hosting on the network needs from the system to listen where others can reach it, asking for admin rights
/// when needed (the system's own prompt). Linux only for now: Windows' firewall rule needs admin too and comes with
/// the Windows round; other systems need nothing.
class ServePorts {
  const ServePorts({this.run = Process.run, this.linux = _isLinux, this.read = _readFile});

  final RunProgram run;
  final bool Function() linux;

  /// A system file's text; null when it is not there or can't be read.
  final String? Function(String path) read;

  static bool _isLinux() => Platform.isLinux;

  static String? _readFile(String path) {
    try {
      return File(path).readAsStringSync();
    } on FileSystemException {
      return null;
    }
  }

  /// The setting kept so normal programs may listen on ports from 80 up (it covers IPv6 too).
  static const sysctlFile = '/etc/sysctl.d/50-run-my-ai-ports.conf';
  static const _setting = 'net.ipv4.ip_unprivileged_port_start';

  /// Linux lets only administrators listen on ports below 1024: asks once (pkexec shows the password prompt) to let
  /// normal programs use ports from 80 up, now and after restarts.
  Future<AdminAnswer> allowLowPorts() async {
    if (!linux()) return AdminAnswer.declined; // asking is built for Linux only so far
    try {
      final r = await run('pkexec', ['sh', '-c', "echo '$_setting = 80' > $sysctlFile && sysctl -w $_setting=80"]);
      // pkexec: 126 the prompt was dismissed; 127 not allowed without asking (no password agent, or not permitted).
      return switch (r.exitCode) {
        0 => AdminAnswer.allowed,
        127 => AdminAnswer.notAsked,
        _ => AdminAnswer.declined,
      };
    } on ProcessException {
      return AdminAnswer.notAsked; // no pkexec
    }
  }

  /// Opens [ports] (TCP) in firewalld for as long as this session runs it, when firewalld runs and would block them,
  /// in the zone the PC's network connections are in (firewalld keeps its rules per zone, and a connection can be in
  /// another zone than the default one): all ports in one go, so firewalld asks for admin rights once (it asks
  /// itself). [FirewallDoors.close] closes them again (one go too); null when nothing was opened: no firewalld, or
  /// the ports are let in already. [FirewallDoors.refused]: they are blocked and opening them was declined or failed;
  /// [FirewallDoors.notAsked] too: the system ended it without asking for the password. [asking] is told the ports
  /// just before firewalld is asked to open them (that is when the system may ask for the password).
  /// Without firewalld running, ufw is asked the same way ([_openUfw]).
  Future<FirewallDoors> openFirewall(List<int> ports, {void Function(List<int> ports)? asking}) async {
    if (!linux()) return _nothing;
    final ProcessResult state;
    try {
      state = await run('firewall-cmd', ['--state']);
    } on ProcessException {
      return _openUfw(ports, asking); // no firewalld
    }
    if (state.exitCode != 0) return _openUfw(ports, asking);
    const nothing = _nothing;
    try {
      // What was opened, as the arguments that close it again.
      final opened = <List<String>>[];
      Future<void> close() async {
        for (final arguments in opened) {
          try {
            await run('firewall-cmd', arguments);
          } on ProcessException {
            // gone meanwhile: nothing to close
          }
        }
      }

      for (final zone in await _zones()) {
        final inZone = [if (zone != null) '--zone=$zone'];
        // --query-port also counts port ranges (Fedora Workstation lets 1025-65535 in).
        final blocked = [
          for (final port in ports)
            if ((await run('firewall-cmd', [...inZone, '--query-port=$port/tcp'])).exitCode != 0) port,
        ];
        if (blocked.isEmpty) continue;
        asking?.call(blocked);
        final clock = Stopwatch()..start();
        final r = await run('firewall-cmd', [...inZone, for (final port in blocked) '--add-port=$port/tcp']);
        if (r.exitCode != 0) {
          await close();
          // 253: not authorized. firewall-cmd says the same when the password prompt was declined and when none could
          // be shown; a person takes longer than a second to decline one.
          // shortcut: told apart by time only; ask polkit itself (pkcheck) if a slow PC gets it wrong.
          final notAsked = r.exitCode == 253 && clock.elapsed < const Duration(seconds: 1);
          return (close: null, refused: true, notAsked: notAsked);
        }
        opened.add([...inZone, for (final port in blocked) '--remove-port=$port/tcp']);
      }
      return opened.isEmpty ? nothing : (close: close, refused: false, notAsked: false);
    } on ProcessException {
      return nothing; // no firewalld
    }
  }

  static const FirewallDoors _nothing = (close: null, refused: false, notAsked: false);

  /// ufw (Ubuntu's firewall), when it is on and drops what no rule lets in. Its rules can be read only with admin
  /// rights, so one admin request (pkexec: the system's password prompt) looks which of [ports] it lets in already and
  /// lets in the others, marked "Run My AI"; [FirewallDoors.close] removes only those, in a second request (Ubuntu
  /// asks for the password at each one). A rule already there is left exactly as it is: adding it again would
  /// change its note.
  Future<FirewallDoors> _openUfw(List<int> ports, void Function(List<int> ports)? asking) async {
    final on = RegExp(r'^\s*ENABLED\s*=\s*"?yes', multiLine: true).hasMatch(read('/etc/ufw/ufw.conf') ?? '');
    final letsAllIn = RegExp(
      r'^\s*DEFAULT_INPUT_POLICY\s*=\s*"?ACCEPT',
      multiLine: true,
    ).hasMatch(read('/etc/default/ufw') ?? '');
    if (!on || letsAllIn) return _nothing;
    asking?.call(ports);
    final ProcessResult r;
    try {
      r = await run('pkexec', ['sh', '-c', _ufwOpen, 'sh', for (final port in ports) '$port']);
    } on ProcessException {
      return (close: null, refused: true, notAsked: true); // no pkexec
    }
    final added = [
      for (final line in '${r.stdout}'.split('\n'))
        if (RegExp(r'^added (\d+)$').firstMatch(line.trim()) case final m?) m[1]!,
    ];
    Future<void> close() async {
      try {
        await run('pkexec', ['sh', '-c', 'for p; do ufw delete allow "\$p/tcp" >/dev/null; done', 'sh', ...added]);
      } on ProcessException {
        // gone meanwhile: nothing to close
      }
    }

    if (r.exitCode != 0) {
      if (added.isNotEmpty) await close();
      // pkexec: 126 the prompt was dismissed; 127 not allowed without asking (no password agent, or not permitted).
      return (close: null, refused: true, notAsked: r.exitCode == 127);
    }
    return added.isEmpty ? _nothing : (close: close, refused: false, notAsked: false);
  }

  /// Run as root with the ports as its arguments: lets in each port no rule lets in from anywhere yet, and says
  /// which it added. Rules of ours that a crash or an unanswered prompt left behind count as added when they are for
  /// one of the ports (so they are closed at Stop), and are removed otherwise.
  static const _ufwOpen = r"""
ours=$(ufw status | sed -nE 's|^([0-9]+)/tcp[[:space:]]+ALLOW.*# Run My AI$|\1|p' | sort -u)
for o in $ours; do
  case " $* " in
    *" $o "*) echo "added $o" ;;
    *) ufw delete allow "$o/tcp" >/dev/null ;;
  esac
done
for p; do
  if ufw status | grep -Eq "^$p(/tcp)?[[:space:]]+ALLOW([[:space:]]+IN)?[[:space:]]+Anywhere([[:space:]]|$)"; then
    continue
  fi
  ufw allow "$p/tcp" comment 'Run My AI' >/dev/null || exit 3
  echo "added $p"
done
""";

  /// The firewalld zones other devices reach this PC through: the zones its network connections are in, without the
  /// ones that let everything in anyway and the ones of virtual networks on this PC (containers, virtual machines,
  /// a shared connection). No connection in any zone: the default zone (named null), unless that lets everything in.
  Future<List<String?>> _zones() async {
    final active = [
      for (final line in '${(await run('firewall-cmd', ['--get-active-zones'])).stdout}'.split('\n'))
        if (line.trim().isNotEmpty && !line.startsWith(' ') && !line.startsWith('\t')) line.trim().split(' ').first,
    ];
    if (active.isEmpty) {
      return '${(await run('firewall-cmd', ['--get-default-zone'])).stdout}'.trim() == 'trusted'
          ? const []
          : const [null];
    }
    const passedOver = {'trusted', 'docker', 'libvirt', 'libvirt-routed', 'nm-shared'};
    return [
      for (final zone in active)
        if (!passedOver.contains(zone)) zone,
    ];
  }
}

/// What [ServePorts.openFirewall] did.
typedef FirewallDoors = ({Future<void> Function()? close, bool refused, bool notAsked});
