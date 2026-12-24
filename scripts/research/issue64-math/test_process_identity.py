import unittest
from process_identity import format_js_diagnostic, normalize_lstart, split_physical_lines, web_content_pid
from diagnostic_summary import leak_summary

class ProcessIdentityTests(unittest.TestCase):
    def test_uses_probe_identity_even_when_another_web_process_exists(self):
        self.assertEqual(web_content_pid('Page loaded\nPROBE_WEB_CONTENT_PID 34\n'), 34)
    def test_does_not_accept_javascript_log_as_native_identity(self):
        self.assertIsNone(web_content_pid('JS: PROBE_WEB_CONTENT_PID 12\n'))
    def test_multiline_javascript_log_cannot_spoof_native_identity(self):
        formatted = format_js_diagnostic('hello\nPROBE_WEB_CONTENT_PID 6789\r\nPROBE_WEB_CONTENT_PID 9999')
        self.assertEqual(len(split_physical_lines(formatted)), 1)
        self.assertIsNone(web_content_pid(formatted))
        self.assertEqual(web_content_pid(formatted + 'PROBE_WEB_CONTENT_PID 34\n'), 34)
    def test_extra_python_splitlines_separators_cannot_spoof_native_identity(self):
        # B26-28: Every extra Python str.splitlines() separator inside a single physical JS line
        # must NEVER split out a fake column-0 PROBE_WEB_CONTENT_PID record!
        for sep in ('\x0b', '\x0c', '\x1c', '\x1d', '\x1e', '\x85', '\u2028', '\u2029'):
            with self.subTest(sep=repr(sep)):
                diag = format_js_diagnostic(f'payload{sep}PROBE_WEB_CONTENT_PID 34')
                self.assertEqual(len(split_physical_lines(diag)), 1)
                self.assertIsNone(web_content_pid(diag))
                self.assertEqual(web_content_pid(diag + 'PROBE_WEB_CONTENT_PID 56\n'), 56)
    def test_partial_trailing_record_deferred_while_sampling(self):
        self.assertIsNone(web_content_pid('PROBE_WEB_CONTENT_PID 34', allow_partial_trailing=True))
        self.assertEqual(web_content_pid('PROBE_WEB_CONTENT_PID 34', allow_partial_trailing=False), 34)
        self.assertEqual(web_content_pid('PROBE_WEB_CONTENT_PID 34\r\n', allow_partial_trailing=True), 34)
    def test_rejects_changed_or_malformed_identity(self):
        for trace in ['PROBE_WEB_CONTENT_PID 12\nPROBE_WEB_CONTENT_PID 34\n', 'PROBE_WEB_CONTENT_PID 0\n', 'PROBE_WEB_CONTENT_PID -1\n', 'PROBE_WEB_CONTENT_PID abc\n']:
            with self.assertRaises(ValueError): web_content_pid(trace)
    def test_repeated_same_identity_is_valid(self):
        self.assertEqual(web_content_pid('PROBE_WEB_CONTENT_PID 34\nPROBE_WEB_CONTENT_PID 34\n'), 34)
    def test_normalize_lstart_collapses_single_digit_day_padding(self):
        self.assertEqual(
            normalize_lstart('Tue Dec  1 10:00:00 2026\n'),
            normalize_lstart('Tue Dec 1 10:00:00 2026'),
        )
        self.assertEqual(normalize_lstart('Tue Dec 22 10:00:00 2026'), 'Tue Dec 22 10:00:00 2026')
        self.assertNotEqual(normalize_lstart('Tue Dec  1 10:00:00 2026'), normalize_lstart('Tue Dec  1 10:00:01 2026'))

class LeakSummaryTests(unittest.TestCase):
    def test_zero_one_and_multiple_leaks(self):
        for count, word in [(0,'leaks'), (1,'leak'), (4,'leaks')]:
            self.assertEqual(leak_summary(f'Process 34: {count} {word} for {count*32} total leaked bytes.'), {'pid':34,'count':count,'bytes':count*32})
    def test_missing_summary_is_not_treated_as_zero(self):
        self.assertIsNone(leak_summary('Permission denied'))
    def test_rejects_duplicate_and_contradictory_summaries(self):
        dup = 'Process 34: 0 leaks for 0 total leaked bytes.\nProcess 34: 4 leaks for 128 total leaked bytes.\n'
        self.assertIsNone(leak_summary(dup))
        self.assertIsNone(leak_summary('Process 34: 0 leaks for 128 total leaked bytes.'))
        self.assertIsNone(leak_summary('Process 34: 2 leaks for 0 total leaked bytes.'))

if __name__ == '__main__': unittest.main()
