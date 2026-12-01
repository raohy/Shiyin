#!/usr/bin/env python3
"""会中助手应用集成检查：隔离 bundle、SHIYIN_HOME、通知通道和本地假模型。

用法：python3 scripts/dev/coach-integration.py --app <隔离的 DEBUG .app> --ctl <shiyinctl>
测试 app 的 bundle id 必须不是 com.weiwei.shiyin。无需麦克风、真实模型或 API key。
"""
import argparse
import json
import os
import plistlib
import socket
import sqlite3
import subprocess
import tempfile
import time
import urllib.request
from pathlib import Path

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--app', required=True, type=Path)
parser.add_argument('--ctl', required=True, type=Path)
args = parser.parse_args()
bundle = plistlib.loads((args.app / 'Contents/Info.plist').read_bytes())
assert bundle['CFBundleIdentifier'] != 'com.weiwei.shiyin', 'Use an isolated test bundle id'
root = Path(__file__).resolve().parents[2]
base = Path(tempfile.mkdtemp(prefix='shiyin-coach-integration-'))
home = base / 'home'
home.mkdir()
channel = 'com.weiwei.shiyin.coach-test.' + base.name
env = dict(os.environ, SHIYIN_DEBUG_CHANNEL=channel)
with socket.socket() as sock:
    sock.bind(('127.0.0.1', 0))
    port = sock.getsockname()[1]
url = f'http://127.0.0.1:{port}'
server_log = (base / 'server.log').open('w')
requests_file = base / 'requests.jsonl'
server = subprocess.Popen(['python3', str(root / 'scripts/dev/fake-llm-server.py'), str(requests_file), str(port)],
                          stdout=server_log, stderr=server_log)
checks = 0


def check(condition, label):
    global checks
    assert condition, label
    checks += 1
    print('PASS', label, flush=True)


def wait(predicate, label, timeout=12):
    until = time.monotonic() + timeout
    while time.monotonic() < until:
        value = predicate()
        if value:
            return value
        time.sleep(.12)
    raise AssertionError('Timeout: ' + label)


def ctl(*parts):
    subprocess.run([str(args.ctl), *map(str, parts)], env=env, check=True, capture_output=True, timeout=8)


def read_json(path):
    try:
        return json.loads(path.read_text())
    except (FileNotFoundError, json.JSONDecodeError):
        return None


def snapshot(mid):
    path = base / 'coach-state.json'
    path.unlink(missing_ok=True)
    ctl('coach', 'show', mid, path)
    return wait(lambda: read_json(path), 'coach state')


def wait_state(mid, predicate, label):
    def ready():
        state = snapshot(mid)
        return state if predicate(state) else None
    return wait(ready, label)


def launch(target_home=home, fake_cli=False):
    subprocess.run(['open', '-g', '-n', '--env', 'SHIYIN_HOME=' + str(target_home),
                    '--env', 'SHIYIN_DEBUG_CHANNEL=' + channel, str(args.app), '--args',
                    '-ApplePersistenceIgnoreState', 'YES', '-AppleLanguages', '(zh-Hans)',
                    '-hasCompletedOnboarding', 'YES', '-hasSeenGuide', 'YES', '-llmProvider', 'none',
                    '-autoSummarize', 'NO', '-correctTranscript', 'NO', '-diarize', 'NO',
                    '-liveTranscription', 'NO', '-compressAudio', 'NO', '-autoDetectLanguage', 'NO',
                    '-meetingDetection', 'NO', '-recordingIsland', 'NO', '-globalHotKey', 'NO', '-mcpEnabled', 'NO',
                    '-debugNoCLI', 'NO' if fake_cli else 'YES', '-debugToolDirectory', str(base / 'tools'),
                    '-debugCoachInterval', '0.5', '-debugCoachTimeout', '2'], check=True)
    path = base / 'ready.json'
    path.unlink(missing_ok=True)

    def ready():
        ctl('state', path)
        return read_json(path)
    wait(ready, 'app launch', timeout=20)


def quit_app():
    ctl('quit')
    time.sleep(.7)


def downgrade_to_v15(connection):
    # 测试使用的是最新建的临时数据库：先按实际顺序撤销 v16～v25，
    # 才能得到可重复升级的历史夹具，不修改用户的数据库。
    connection.executescript("""
        DROP TABLE mic_pauses;
        ALTER TABLE speakers DROP COLUMN learn_voice;
        ALTER TABLE meetings DROP COLUMN shared_id;
        DROP TABLE meeting_shares;
        ALTER TABLE meetings DROP COLUMN shared_from;
        DROP TABLE glossary_group_terms;
        DROP TABLE glossary_groups;
        ALTER TABLE jobs DROP COLUMN priority;

        DROP INDEX meetings_folder;
        ALTER TABLE meetings ADD COLUMN folder TEXT NOT NULL DEFAULT '';
        UPDATE meetings SET folder = COALESCE((SELECT name FROM folders WHERE folders.id = meetings.folder_id), '');
        ALTER TABLE meetings DROP COLUMN folder_id;
        ALTER TABLE folder_rules RENAME TO folder_rules_v19;
        ALTER TABLE folders RENAME TO folders_v19;
        CREATE TABLE folders (name TEXT PRIMARY KEY, created_at TEXT NOT NULL);
        INSERT INTO folders (name, created_at) SELECT name, created_at FROM folders_v19;
        CREATE TABLE folder_rules (
          folder TEXT PRIMARY KEY, keywords TEXT NOT NULL DEFAULT '[]', people TEXT NOT NULL DEFAULT '[]',
          template_id TEXT, series_id INTEGER REFERENCES series(id) ON DELETE SET NULL, created_at TEXT NOT NULL
        );
        INSERT INTO folder_rules (folder, keywords, people, template_id, series_id, created_at)
          SELECT f.name, r.keywords, r.people, r.template_id, r.series_id, r.created_at
          FROM folder_rules_v19 r JOIN folders_v19 f ON f.id = r.folder_id;
        DROP TABLE folder_rules_v19;
        DROP TABLE folders_v19;

        ALTER TABLE notes_versions DROP COLUMN template_id;
        ALTER TABLE meetings DROP COLUMN notes_template;
        ALTER TABLE documents DROP COLUMN at;
        DROP TABLE meeting_edits;
        DELETE FROM grdb_migrations WHERE identifier IN
          ('v16','v17','v18','v19','v20','v21','v22','v23','v24','v25');
        """)


def remove_organizing_migrations(connection):
    downgrade_to_v15(connection)
    connection.execute('DROP INDEX meetings_series')
    connection.execute('ALTER TABLE meetings DROP COLUMN series_id')
    connection.execute('ALTER TABLE meetings DROP COLUMN folder_decided')
    for table in ['folder_rules', 'series_rejected', 'series', 'folders']:
        connection.execute('DROP TABLE ' + table)
    connection.execute("DELETE FROM grdb_migrations WHERE identifier IN ('v13','v14','v15')")


def query(sql, parameters=(), target_home=home):
    with sqlite3.connect(f'file:{target_home}/shiyin.sqlite?mode=ro', uri=True) as connection:
        return connection.execute(sql, parameters).fetchall()


def preparation(title='供应商评审'):
    data = {'background': '讨论供应商交付范围', 'goals': '确认接口费用、日期和验收标准', 'role': '采购方',
            'initialQuestions': '验收标准是什么？', 'enabled': True}
    path = base / 'preparation.json'
    path.write_text(json.dumps(data, ensure_ascii=False))
    result = base / 'prepared.json'
    result.unlink(missing_ok=True)
    ctl('coach', 'prepare', title, path, result)
    return wait(lambda: read_json(result), 'save preparation')['id']


def requests():
    if not requests_file.exists():
        return []
    return [r for line in requests_file.read_text().splitlines()
            if (r := json.loads(line))['path'] == '/v1beta/interactions']


def mode(value):
    body = json.dumps(value).encode()
    with urllib.request.urlopen(urllib.request.Request(url + '/__mode', data=body,
                                headers={'Content-Type': 'application/json'}), timeout=3):
        pass


def response(seq, text='接口部分的費用和交付日期何時確認？', delay=0, **extra):
    mode(dict(responses={'coach': {'summary': '接口費用與交付範圍尚待確認。', 'questions': [
        {'text': text, 'reason': '接口需要單獨評估。', 'segment': seq, 'priority': 1}]}}, delay=delay, **extra))


try:
    def server_ready():
        try:
            mode({})
            return True
        except OSError:
            return False
    wait(server_ready, 'fake server HTTP')
    launch()
    display_mid = preparation('实时复核显示检查')
    ctl('select', display_mid)
    ctl('record-sim', base / 'missing-audio.wav', 1, 0)
    display_path = base / 'recording-display.json'

    def display_state():
        display_path.unlink(missing_ok=True)
        ctl('recordtextshow', display_path)
        return read_json(display_path)

    wait(display_state, 'simulated recording display')
    ctl('recordtext', display_mid, 'draft', 0, 6, '快稿误识别')
    ctl('recordtext', display_mid, 'draft', 6, 10, '第二段快稿')
    ctl('recordtext', display_mid, 'preview', 10, 18, '暂定快稿')
    display = wait(lambda: (s if (s := display_state()) and len(s['lines']) == 2 and s['preview'] else None), 'quick transcript display')
    check([line['text'] for line in display['lines']] == ['快稿误识别', '第二段快稿'], '录音中先显示实时快稿')
    ctl('recordtext', display_mid, 'review', 0, 18, '复核后的文字')
    display = wait(lambda: (s if (s := display_state()) and s['reviewedThrough'] == 18 else None), 'reviewed transcript display')
    check([line['text'] for line in display['lines']] == ['复核后的文字']
          and display['lines'][0]['reviewed'] and not display['preview'], '复核完成后替换对应快稿并隐藏已覆盖暂定文字')
    check(query("SELECT kind, text FROM segments WHERE meeting_id=? ORDER BY id", (display_mid,)) == [
        ('live', '快稿误识别'), ('live', '第二段快稿'), ('reviewed', '复核后的文字')], '显示替换不覆盖保存的快稿与复核稿')
    ctl('recordtext', display_mid, 'draft', 17, 22, '横跨复核边界')
    ctl('recordtext', display_mid + 9999, 'review', 18, 30, '其他会议迟到结果')
    display = wait(lambda: (s if (s := display_state()) and len(s['lines']) == 2 else None), 'boundary draft')
    check(display['lines'][1]['text'] == '横跨复核边界' and display['reviewedThrough'] == 18, '跨边界快稿保留且其他会议不能更改当前显示')
    ctl('recordtext', display_mid, 'review', 18, 30, '第二段复核')
    display = wait(lambda: (s if (s := display_state()) and s['reviewedThrough'] == 30 else None), 'adjacent review')
    check([line['text'] for line in display['lines']] == ['复核后的文字', '第二段复核'], '后续复核完整覆盖后移除跨界快稿')
    ctl('recordtext', display_mid, 'draft', 30, 35, '仍需保留的快稿')
    ctl('recordtext', display_mid, 'review', 30, 36, ' ')
    display = wait(lambda: (s if (s := display_state()) and s['reviewedThrough'] == 36 else None), 'empty review')
    check(display['lines'][-1]['text'] == '仍需保留的快稿', '空复核结果不抹掉快稿')
    ctl('snapshot', base / 'recording-reviewed.png', 'light', 'recording-lines')
    wait(lambda: (base / 'recording-reviewed.png').exists(), 'reviewed transcript snapshot')
    ctl('record', 'stop')
    wait(lambda: query('SELECT source FROM meetings WHERE id=?', (display_mid,))[0][0] == 'prepared', 'simulated recording stopped')
    mid = preparation()
    check(mid > 0 and query('SELECT source FROM meetings WHERE id=?', (mid,))[0][0] == 'prepared', '会前创建待录音会议')
    quit_app()
    launch()
    check(snapshot(mid)['state']['preparation']['goals'] == '确认接口费用、日期和验收标准', '会前资料重启保留')
    ctl('llmprovider', 'gemini', 'local-test-model')
    ctl('llmkey', 'gemini', 'local-test-key')
    ctl('llmurl', 'gemini', url)
    ctl('coach', 'start', mid)
    ctl('coach', 'append', mid, 10, '快稿错误：月底全部免费交付。')
    ctl('coach', 'analyze', mid)
    time.sleep(.7)  # 也等一次自动分析周期，确认不会消费快稿。
    s = snapshot(mid)
    check(not requests() and s['state']['nextSeq'] == 0, '只有快稿时手动与自动分析均不发送模型请求')
    ctl('coach', 'review', mid, 10, '月底交付，接口部分还需要单独评估。')
    s = wait_state(mid, lambda s: s['state']['nextSeq'] == 1, 'first analysis')
    check(len(s['state']['questions']) == 2 and '费用' in s['state']['questions'][1]['text'], '自动分析产生简体问题')
    check(s['state']['questions'][1]['time'] == 10, '问题时间来自音频复核稿')
    payload = json.loads(requests()[0]['body']['input'])
    check(payload['preparation']['role'] == '采购方' and payload['newTranscript'][0]['seq'] == 0, '模型收到目标角色和新增复核稿')
    check(payload['transcriptSource'] == 'audio_review' and '全部免费' not in json.dumps(payload, ensure_ascii=False), 'LLM 输入明确标注复核来源并排除快稿')
    count = len(requests())
    time.sleep(1.2)
    check(len(requests()) == count, '无新增内容不重复调用模型')
    question_id = s['state']['questions'][1]['id']
    ctl('coach', 'mark', mid, question_id, 'asked')
    response(1)
    ctl('coach', 'review', mid, 30, '接口费用的评估还没有确定时间。')
    s = wait_state(mid, lambda s: s['state']['nextSeq'] == 2, 'duplicate analysis')
    check(len(s['state']['questions']) == 2 and s['state']['questions'][1]['status'] == 'asked', '重复问题合并并保留已问状态')
    response(2, '验收失败后的整改期限如何约定？', delay=.8)
    previous_count = len(requests())
    ctl('coach', 'review', mid, 40, '验收失败时需要整改，但期限还没有约定。')
    wait_state(mid, lambda s: s['busy'], 'in-flight request')
    wait(lambda: len(requests()) > previous_count, 'request sent')
    before = len(requests())
    ctl('coach', 'analyze', mid)
    ctl('coach', 'mark', mid, s['state']['questions'][0]['id'], 'ignored')
    s = wait_state(mid, lambda s: s['state']['nextSeq'] == 3 and not s['busy'], 'concurrent merge')
    check(len(requests()) == before and len(s['state']['questions']) == 3, '分析请求不重叠')
    check(s['state']['questions'][0]['status'] == 'ignored', '响应合并保留分析期间用户的修改')
    ctl('coach', 'pause', mid)
    mode({'bad_key': True})
    ctl('coach', 'review', mid, 50, '还需要确认项目负责人。')
    ctl('coach', 'resume', mid)
    ctl('coach', 'analyze', mid)
    s = wait_state(mid, lambda s: not s['busy'] and '分析失败' in s['message'], 'provider failure')
    ctl('coach', 'pause', mid)
    check(s['state']['nextSeq'] == 3 and len(s['state']['questions']) == 3, '模型失败保留问题和分析游标')
    response(3, '项目负责人是谁？')
    ctl('coach', 'resume', mid)
    wait_state(mid, lambda s: s['state']['nextSeq'] == 4, 'retry failed batch')
    check(True, '失败后重试会处理同一批文字')
    ctl('coach', 'pause', mid)
    response(4, '是否需要额外采购资源？', delay=5)
    ctl('coach', 'review', mid, 60, '资源需要额外采购。')
    ctl('coach', 'resume', mid)
    wait_state(mid, lambda s: s['busy'], 'timeout request')
    ctl('coach', 'pause', mid)
    s = wait_state(mid, lambda s: not s['busy'] and '超时' in s['message'], 'analysis timeout')
    time.sleep(3.4)
    check(snapshot(mid)['state']['nextSeq'] == 4, '超时的迟到响应不能写入')
    response(4, '是否需要额外采购资源？', delay=.8)
    ctl('coach', 'resume', mid)
    wait_state(mid, lambda s: s['busy'], 'disable request')
    ctl('coach', 'enabled', mid, 0)
    time.sleep(1.1)
    check(snapshot(mid)['state']['nextSeq'] == 4, '关闭助手取消响应并保留游标')
    response(4, '是否需要额外采购资源？')
    ctl('coach', 'enabled', mid, 1)
    wait_state(mid, lambda s: s['state']['nextSeq'] == 5, 'enable retry')
    ctl('coach', 'pause', mid)
    count = len(requests())
    response(5, '接口文档由谁提供？')
    ctl('coach', 'review', mid, 70, '接口文档稍后提供。')
    time.sleep(1.1)
    check(len(requests()) == count, '暂停不发起自动分析')
    ctl('coach', 'resume', mid)
    wait_state(mid, lambda s: s['state']['nextSeq'] == 6, 'resume analysis')
    response(6, '测试环境什么时候开放？', delay=1)
    ctl('coach', 'review', mid, 80, '测试环境还没开放。')
    wait_state(mid, lambda s: s['busy'], 'stop request')
    ctl('coach', 'stop', mid)
    time.sleep(1.3)
    s = snapshot(mid)
    check(s['active'] == -1 and s['state']['nextSeq'] == 6, '停止录音后迟到响应不能写入')
    response(6, '测试环境什么时候开放？')
    ctl('coach', 'start', mid)
    wait_state(mid, lambda s: s['state']['nextSeq'] == 7, 'consume remaining text')
    ctl('coach', 'finish', mid)
    ctl('coach', 'open', mid)
    ctl('snapshot', base / 'questions-light.png', 'light', 'coach')
    ctl('snapshot', base / 'questions-dark.png', 'dark', 'coach')
    ctl('resummarize', mid)
    wait(lambda: query('SELECT notes FROM meetings WHERE id=?', (mid,))[0][0], 'final notes')
    check('Meeting preparation and suggested questions' in requests()[-1]['body']['input'], '会后整理带入目标与问题且不当成事实')
    saved = snapshot(mid)['state']
    quit_app()
    launch()
    check(snapshot(mid)['state'] == saved, '会后清单和问题状态重启保留')
    ctl('trash', mid)
    ctl('purge', mid)
    wait(lambda: not query('SELECT state FROM meeting_assistance WHERE meeting_id=?', (mid,)), 'cascade deletion')
    check(True, '删除会议级联清理助手数据')
    failure_id = preparation('录音失败保留准备')
    ctl('select', failure_id)
    ctl('record-sim', base / 'missing-audio.wav', 1, 0)
    wait(lambda: query('SELECT source FROM meetings WHERE id=?', (failure_id,))[0][0] == 'recording', 'recording started')
    check(snapshot(failure_id)['active'] == failure_id, '开始录音复用准备会议并启动助手')
    ctl('record', 'stop')
    wait(lambda: query('SELECT source FROM meetings WHERE id=?', (failure_id,))[0][0] == 'prepared', 'empty recording stopped')
    check(snapshot(failure_id)['state']['preparation']['goals'] == '确认接口费用、日期和验收标准', '未录到声音时保留同一场会前准备')
    ctl('coach', 'open', failure_id)
    ctl('snapshot', base / 'prepared.png', 'light', 'prepared')
    quit_app()
    upgrade_home = base / 'upgrade-home'
    upgrade_home.mkdir()
    with sqlite3.connect(home / 'shiyin.sqlite') as source, sqlite3.connect(upgrade_home / 'shiyin.sqlite') as target:
        source.backup(target)
        remove_organizing_migrations(target)
        target.execute('DROP TRIGGER clean_lines_text')
        target.execute('DROP TABLE clean_lines')
        target.execute("DELETE FROM grdb_migrations WHERE identifier='v12'")
        target.execute('DROP TABLE meeting_assistance')
        target.execute("DELETE FROM grdb_migrations WHERE identifier='v11'")
        target.execute("UPDATE meetings SET source='transcript'")
    launch(upgrade_home)
    check(bool(query("SELECT identifier FROM grdb_migrations WHERE identifier='v11'", target_home=upgrade_home))
          and bool(list((upgrade_home / 'backups').glob('*.sqlite'))), '旧数据库升级到 v11 前自动备份')
    quit_app()
    v11_home = base / 'v11-home'
    v11_home.mkdir()
    original_preparation = query(
        'SELECT state FROM meeting_assistance WHERE meeting_id=?', (failure_id,))[0][0]
    with sqlite3.connect(home / 'shiyin.sqlite') as source, sqlite3.connect(v11_home / 'shiyin.sqlite') as target:
        source.backup(target)
        remove_organizing_migrations(target)
        target.execute('DROP TRIGGER clean_lines_text')
        target.execute('DROP TABLE clean_lines')
        target.execute("DELETE FROM grdb_migrations WHERE identifier='v12'")
    launch(v11_home)
    check(query('SELECT state FROM meeting_assistance WHERE meeting_id=?', (failure_id,), target_home=v11_home)[0][0]
          == original_preparation, 'v11 升级保留已有助手准备和问题状态')
    check(bool(query("SELECT identifier FROM grdb_migrations WHERE identifier='v12'", target_home=v11_home))
          and bool(query("SELECT name FROM sqlite_master WHERE name='clean_lines'", target_home=v11_home)),
          'v12 正确创建精简逐字稿表')
    backups = list((v11_home / 'backups').glob('*before-v12.sqlite'))
    check(bool(backups), 'v12 升级前创建独立数据库备份')
    with sqlite3.connect(f'file:{backups[0]}?mode=ro', uri=True) as backup:
        check(backup.execute('SELECT state FROM meeting_assistance WHERE meeting_id=?', (failure_id,)).fetchone()[0]
              == original_preparation and not backup.execute("SELECT identifier FROM grdb_migrations WHERE identifier='v12'").fetchall(),
              '备份保留原 v11 助手数据及迁移版本')
    quit_app()
    v12_home = base / 'v12-home'
    v12_home.mkdir()
    with sqlite3.connect(home / 'shiyin.sqlite') as source, sqlite3.connect(v12_home / 'shiyin.sqlite') as target:
        source.backup(target)
        remove_organizing_migrations(target)
        target.execute("UPDATE meetings SET folder='保留的旧文件夹' WHERE id=?", (failure_id,))
        target.execute('''INSERT INTO segments(meeting_id,seq,start,"end",text,low_confidence,kind)
                          VALUES (?,0,0,1,'测试原文',0,'final')''', (failure_id,))
        segment = target.execute('SELECT last_insert_rowid()').fetchone()[0]
        target.execute('INSERT INTO clean_lines(segment_id,text) VALUES (?,?)', (segment, '保留的精简稿'))
    launch(v12_home)
    check(query('SELECT text FROM clean_lines WHERE segment_id=?', (segment,), target_home=v12_home)[0][0]
          == '保留的精简稿', 'v12 升级保留已有精简稿')
    check(bool(query("SELECT identifier FROM grdb_migrations WHERE identifier='v15'", target_home=v12_home))
          and bool(query("SELECT name FROM folders WHERE name='保留的旧文件夹'", target_home=v12_home)),
          '文件夹迁移到 v15 并保留旧会议分类')
    check(bool(list((v12_home / 'backups').glob('*before-v13.sqlite'))), 'v13 文件夹迁移前保留 v12 备份')
    quit_app()
    v15_home = base / 'v15-home'
    v15_home.mkdir()
    with sqlite3.connect(home / 'shiyin.sqlite') as source, sqlite3.connect(v15_home / 'shiyin.sqlite') as target:
        source.backup(target)
        downgrade_to_v15(target)
    launch(v15_home)
    check(query('SELECT state FROM meeting_assistance WHERE meeting_id=?', (failure_id,), target_home=v15_home)[0][0]
          == original_preparation, 'v15 升级保留助手状态')
    check(bool(query("SELECT identifier FROM grdb_migrations WHERE identifier='v16'", target_home=v15_home))
          and bool(query("SELECT name FROM sqlite_master WHERE name='meeting_edits'", target_home=v15_home)),
          'v16 创建会议编辑快照表')
    backups = list((v15_home / 'backups').glob('*before-v16.sqlite'))
    check(bool(backups), 'v16 迁移前保留 v15 备份')
    with sqlite3.connect(f'file:{backups[0]}?mode=ro', uri=True) as backup:
        check(backup.execute('SELECT state FROM meeting_assistance WHERE meeting_id=?', (failure_id,)).fetchone()[0]
              == original_preparation and not backup.execute("SELECT identifier FROM grdb_migrations WHERE identifier='v16'").fetchall(),
              'v15 备份保留助手状态和原数据库版本')
    quit_app()
    tools = base / 'tools'
    tools.mkdir()
    fake_cli = '''#!/usr/bin/env python3
import os,sys,time
from pathlib import Path
if '-p' not in sys.argv:
    print('{"loggedIn":true}')
    sys.exit(0)
sys.stdin.read()
(Path(os.environ['SHIYIN_HOME'])/'cli-pid.txt').write_text(str(os.getpid()))
time.sleep(20)
print('{"structured_output":{"summary":"fake","questions":[]}}')
'''
    for name in ['claude', 'codex']:
        executable = tools / name
        executable.write_text(fake_cli)
        executable.chmod(0o755)
    fake_agy = tools / 'agy'
    fake_agy.write_text('''#!/usr/bin/env python3
import json,sys
schema = json.load(open(sys.argv[sys.argv.index('--json-schema') + 1], encoding='utf-8'))
priority = schema['properties']['questions']['items']['properties']['priority']
if priority.get('type') != 'integer' or 'enum' in priority:
    print(json.dumps({'status': 'ERROR', 'error': 'INVALID_ARGUMENT: priority enum cannot be empty'}))
    sys.exit(1)
print(json.dumps({'status': 'SUCCESS', 'structured_output': {'summary': '接口待确认', 'questions': [
    {'text': '谁负责接口？', 'reason': '负责人未定', 'segment': 0, 'priority': 9}]}}))
''')
    fake_agy.chmod(0o755)
    launch(fake_cli=True)
    cli_mid = preparation('本地假 CLI 取消检查')
    ctl('llmprovider', 'claude', '')
    ctl('coach', 'start', cli_mid)
    ctl('coach', 'review', cli_mid, 0, '需要确认接口范围。')
    pid_file = home / 'cli-pid.txt'
    pid = int(wait(lambda: pid_file.read_text() if pid_file.exists() else None, 'fake CLI start'))

    def terminated():
        try:
            os.kill(pid, 0)
            return False
        except ProcessLookupError:
            return True
    ctl('coach', 'stop', cli_mid)
    wait(terminated, 'CLI stopped')
    check(snapshot(cli_mid)['state']['nextSeq'] == 0, '停止助手会终止 CLI 子进程')
    pid_file.unlink()
    ctl('coach', 'start', cli_mid)
    pid = int(wait(lambda: pid_file.read_text() if pid_file.exists() else None, 'second fake CLI start'))
    ctl('coach', 'pause', cli_mid)
    wait_state(cli_mid, lambda s: '超时' in s['message'] and not s['busy'], 'CLI timeout')
    wait(terminated, 'CLI terminated after timeout')
    check(snapshot(cli_mid)['state']['nextSeq'] == 0, 'CLI 超时终止且保留待分析内容')
    ctl('coach', 'stop', cli_mid)
    agy_mid = preparation('本地假 agy 格式兼容检查')
    ctl('llmprovider', 'agy', '')
    ctl('coach', 'start', agy_mid)
    ctl('coach', 'review', agy_mid, 12, '接口负责人还没有确定。')
    s = wait_state(agy_mid, lambda s: s['state']['nextSeq'] == 1 and not s['busy'], 'agy coach analysis')
    check(any(q['text'] == '谁负责接口？' and q['priority'] == 3 and q['time'] == 12
              for q in s['state']['questions']), 'agy 接受会中提问格式并限制返回的优先级')
    print(f'应用集成检查通过：{checks} 项；测试结果：{base}', flush=True)
finally:
    try:
        quit_app()
    finally:
        server.terminate()
        server.wait(timeout=5)
        server_log.close()
        print('Test artifacts:', base, flush=True)
