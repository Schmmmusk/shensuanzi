import 'dart:io';
import 'package:sqlite3/sqlite3.dart';
import 'package:shensuanzi_app/shensuanzi_app.dart';
import 'package:shensuanzi_core/shensuanzi_core.dart';
import 'package:shensuanzi_core/sqlite_local.dart';
import 'package:test/test.dart';
import 'package:path/path.dart' as path;

void mig(Directory scratch) {
  final p = File(
    path.join('..', 'shensuanzi_core', 'test', 'fixtures', 'v1_empty.db'),
  ).copySync(path.join(scratch.path, 'migrate.db')).path;
  final v1 = sqlite3.open(p);
  v1.execute("PRAGMA foreign_keys=OFF");
  v1.execute(
    "INSERT INTO documents(id,doc_no,doc_type,status,party_id,total_amount,paid_amount,occurred_at,created_at,updated_at) VALUES ('orphan','QA-R','sale','confirmed','missing',0,0,1,1,1)",
  );
  v1.execute(
    "INSERT INTO document_lines(id,document_id,product_id,quantity,unit_price,amount) VALUES ('ln','orphan','missing-product',1,0,0)",
  );
  v1.dispose();
  final invalid = throwsA(
    isA<StateError>().having((e) => e.message, '原因', contains('外键')),
  );
  expect(() => Db.open(p).close(), invalid);
  final raw = sqlite3.open(p);
  expect(raw.userVersion, lessThan(Schema.version));
  raw.dispose();
  expect(() => Db.open(p).close(), invalid);
  // 旧程序可能已经提交最后的版本号，再次打开这种历史坏库也要拒绝。
  final oldVersion = sqlite3.open(p);
  oldVersion.userVersion = Schema.version;
  oldVersion.dispose();
  expect(() => Db.open(p).close(), invalid);
  expect(File('$p.before-v1').existsSync(), isTrue);
}

Future<void> wrongFile(Directory scratch) async {
  final p = path.join(scratch.path, 'sample-main.db');
  final b = Db.open(p);
  b.raw.execute(
    "INSERT INTO parties(id,name,created_at,updated_at) VALUES ('c','样本',1,1)",
  );
  b.close();
  final wrong = path.join(
    scratch.path,
    'shensuanzi-m-schema${Schema.version}-20260401-0900.db',
  );
  final foreign = sqlite3.open(wrong);
  foreign.execute('CREATE TABLE notes(body TEXT)');
  foreign.userVersion = Schema.version;
  foreign.dispose();
  final res = await restoreFromCandidate(
    candidatePath: wrong,
    databasePath: p,
    currentSchemaVersion: Schema.version,
    source: RecoverySource.manualBackup,
    time: DateTime(2026, 4, 1),
  );
  expect(res.ok, isFalse);
  expect(res.archivedPath, isNull);
  final check = Db.open(p);
  try {
    expect(check.raw.select('SELECT id FROM parties').single['id'], 'c');
  } finally {
    check.close();
  }
}

void main() {
  useLocalSqlite();
  late Directory temp;
  setUp(() => temp = Directory.systemTemp.createTempSync('ssz-recovery-test-'));
  tearDown(() => temp.deleteSync(recursive: true));
  test('重开恢复后的活动账本，孤立 WAL 不会替换迁移备份的内容', () async {
    final dir = temp;
    final fixture = File(
      path.join('..', 'shensuanzi_core', 'test', 'fixtures', 'v1_empty.db'),
    );
    final backupSource = fixture
        .copySync(path.join(dir.path, 'backup-source.db'))
        .path;
    final seed = sqlite3.open(backupSource);
    seed.execute('PRAGMA journal_mode=WAL');
    seed.execute(
      "INSERT INTO parties(id,name,created_at,updated_at) VALUES ('backup-only','样本一',1,1)",
    );
    seed.dispose();
    Db.open(backupSource).close();
    final candidate = '$backupSource.before-v1';
    final old = sqlite3.open(
      fixture.copySync(path.join(dir.path, 'old.db')).path,
    );
    old.execute('PRAGMA journal_mode=WAL');
    old.execute('PRAGMA wal_autocheckpoint=0');
    old.execute('PRAGMA wal_checkpoint(TRUNCATE)');
    old.execute(
      "INSERT INTO parties(id,name,created_at,updated_at) VALUES ('old-only','样本二',2,2)",
    );
    final target = path.join(dir.path, 'target.db');
    File(path.join(dir.path, 'old.db-wal')).copySync('$target-wal');
    old.dispose();
    final r = await restoreFromCandidate(
      candidatePath: candidate,
      databasePath: target,
      currentSchemaVersion: Schema.version,
      source: RecoverySource.beforeMigration,
      time: null,
    );
    final active = Db.open(target);
    final ids = active.raw
        .select('SELECT id FROM parties ORDER BY id')
        .map((x) => x['id'])
        .toList();
    active.close();
    expect(r.ok, isTrue);
    expect(ids, ['backup-only']);
  });
  test('升级遇到孤立引用后，再次打开仍拒绝该库', () => mig(temp));
  test('正常 SQLite 的其他应用文件不能替换活动账本', () => wrongFile(temp));
  test('并发手动备份独立保留，共用目录中其他应用的文件保留', () async {
    final data = Directory(path.join(temp.path, 'data'))..createSync();
    final target = Directory(path.join(temp.path, 'chosen'))..createSync();
    final db = Db.open(path.join(data.path, 'shensuanzi.db'));
    try {
      final stamp = DateTime(2026, 1, 6, 10, 0);
      final service = BackupService(
        dataDirectory: data.path,
        backupDirectory: target.path,
        schemaVersion: Schema.version,
        now: () => stamp,
      );
      final userTemp = File(path.join(target.path, 'sample_workfile.tmp'))
        ..writeAsStringSync('synthetic');
      final userProbe = File(path.join(target.path, '.probe-unrelated'))
        ..writeAsStringSync('synthetic');
      final control = File(path.join(target.path, 'keep.txt'))
        ..writeAsStringSync('synthetic');
      final a = service.autoBackup(db: db, hasContent: true);
      final m = service.backupNow(db: db);
      final outcomes = await Future.wait([a, m]);
      expect(outcomes.every((o) => o.ok), isTrue);
      expect(outcomes[0].path, isNot(outcomes[1].path));
      expect(
        BackupFileName.tryParse(path.basename(outcomes[1].path!))!.manual,
        isTrue,
      );
      expect(userTemp.existsSync(), isTrue);
      expect(userProbe.existsSync(), isTrue);
      expect(control.existsSync(), isTrue);
    } finally {
      db.close();
    }
  });
}
