// Runs the fake GitHub over HTTP for manual / end-to-end testing:
//   dart run test/support/run_fake_github.dart 9000
// Repo: me/data, token: test-token
import 'fake_github.dart';

Future<void> main(List<String> args) async {
  final port = args.isNotEmpty ? int.parse(args[0]) : 9000;
  final fake = await FakeGitHub.start(port: port);
  print('FAKE_GITHUB_READY ${fake.baseUri.port}');
}
