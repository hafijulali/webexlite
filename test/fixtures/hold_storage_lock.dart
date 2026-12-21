import 'dart:io';

Future<void> main(List<String> args) async {
  final lock = await File(args.single).open(mode: FileMode.append);
  await lock.lock(FileLock.exclusive);
  stdout.writeln('locked');
  await stdin.first;
  await lock.unlock();
  await lock.close();
}
