import io
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import notify


class Notifications(unittest.TestCase):
    def test_independent_retries_and_baseline(self):
        with tempfile.TemporaryDirectory() as folder, patch.object(notify, "HOME", Path(folder)), \
                patch.object(notify, "feishu") as fs, patch.object(notify, "wechat") as wx:
            notify.save(Path(folder)/"feishu.json", dict(enabled=True, hook="fake"))
            notify.save(Path(folder)/"wechat.json", dict(enabled=True, target="test"))
            base = dict(id="1", type="招标公告", date="2026-12-30", city="南京",
                        title="项目", url="https://example.org/1")
            log = io.StringIO()
            notify.deliver([base], [], log)
            fs.assert_not_called()
            wx.assert_not_called()
            rows = [base, dict(base, id="2"), dict(base, id="3", type="采购计划", intent=True)]
            wx.side_effect = RuntimeError("secret-value")
            notify.deliver(rows, [base], log)
            self.assertIn("新增 1 条", fs.call_args.args[1])
            self.assertNotIn("secret-value", log.getvalue())
            wx.side_effect = None
            notify.deliver(rows, rows, log)
            notify.deliver(rows, rows, log)
            self.assertEqual(fs.call_count, 1)
            self.assertEqual(wx.call_count, 2)

    def test_feishu_checks_response_and_signs(self):
        with patch("notify.urllib.request.build_opener") as opener:
            post = opener.return_value.open
            post.return_value.__enter__.return_value = io.BytesIO(b'{"code":1}')
            with self.assertRaises(RuntimeError):
                notify.feishu(dict(hook="https://open.feishu.cn/open-apis/bot/v2/hook/test",
                                   secret="test"), "公告")
            body = json.loads(post.call_args.args[0].data)
            self.assertTrue(body["sign"])
            self.assertEqual(body["content"]["text"], "公告")

    def test_wechat_command(self):
        with patch("notify.shutil.which", return_value="openclaw.exe"), \
                patch("notify.subprocess.run") as run:
            notify.wechat(dict(target="recipient", account="test"), "标题 & 内容")
            self.assertEqual(run.call_args.args[0], ["openclaw.exe", "message", "send",
                             "--channel", "openclaw-weixin", "--target", "recipient",
                             "--account", "test", "--message", "标题 & 内容"])
