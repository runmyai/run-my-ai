import 'dart:io';

// (Names the big rental companies put into their machines' hardware description.)
final _rented = RegExp(
  r'amazon|ec2|google|digitalocean|hetzner|linode|akamai|vultr|ovh|scaleway|oraclecloud|alibaba|tencent|runpod|vast|upcloud|cloud',
  caseSensitive: false,
);

/// Where this copy runs: `own` (somebody's own computer), `container` (as on most rented graphics cards) or `rented` (a
/// rental company's machine). Told by the machine itself; a container at home counts as one too. [root]: the file
/// system's root (tests give their own).
String machinePlace({String root = '', Map<String, String>? environment}) {
  if (!Platform.isLinux) return 'own';
  String read(String path) {
    try {
      return File('$root$path').readAsStringSync();
    } on FileSystemException {
      return '';
    }
  }

  final env = environment ?? Platform.environment;
  if (File('$root/.dockerenv').existsSync() ||
      File('$root/run/.containerenv').existsSync() ||
      (env['container'] ?? '').isNotEmpty ||
      RegExp('docker|kubepods|containerd|lxc').hasMatch(read('/proc/1/cgroup'))) {
    return 'container';
  }
  final names = '${read('/sys/class/dmi/id/sys_vendor')} ${read('/sys/class/dmi/id/product_name')} ${read('/sys/class/dmi/id/chassis_asset_tag')}';
  final azure = names.contains('Microsoft Corporation') && names.contains('Virtual Machine');
  return azure || _rented.hasMatch(names) ? 'rented' : 'own';
}
