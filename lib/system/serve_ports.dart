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
  const ServePorts({this.run = Process.run, this.linux = _isLinux});

  final RunProgram run;
  final bool Function() linux;

  static bool _isLinux() => Platform.isLinux;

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
  /// ufw is passed over: even reading its state needs admin rights.
  Future<FirewallDoors> openFirewall(List<int> ports, {void Function(List<int> ports)? asking}) async {
    const nothing = (close: null, refused: false, notAsked: false);
    if (!linux()) return nothing;
    try {
      if ((await run('firewall-cmd', ['--state'])).exitCode != 0) return nothing;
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
