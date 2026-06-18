#!/usr/bin/env python3
import unittest
from unittest.mock import patch

import health_check


class RetryHealthCheckTests(unittest.TestCase):
    def test_success_after_transient_failure(self):
        responses = [
            ("CRITICAL", "Connection refused", 0),
            ("OK", "HTTP 200", 200),
        ]

        def check_once():
            return responses.pop(0)

        with patch("health_check.time.sleep") as sleep:
            status, detail, value, attempts, latency_ms = health_check.run_with_retries(
                check_once,
                retries=3,
                backoff_seconds=1,
            )

        self.assertEqual(status, "OK")
        self.assertEqual(detail, "HTTP 200")
        self.assertEqual(value, 200)
        self.assertEqual(attempts, 2)
        self.assertGreaterEqual(latency_ms, 0)
        sleep.assert_called_once_with(1)

    def test_exhausted_transient_retries_use_exponential_backoff(self):
        attempts_seen = []

        def check_once():
            attempts_seen.append(1)
            return "CRITICAL", "Connection timeout (1s)", 0

        with patch("health_check.time.sleep") as sleep:
            status, detail, value, attempts, latency_ms = health_check.run_with_retries(
                check_once,
                retries=3,
                backoff_seconds=1,
            )

        self.assertEqual(status, "CRITICAL")
        self.assertEqual(detail, "Connection timeout (1s)")
        self.assertEqual(value, 0)
        self.assertEqual(attempts, 4)
        self.assertEqual(len(attempts_seen), 4)
        self.assertGreaterEqual(latency_ms, 0)
        self.assertEqual([call.args[0] for call in sleep.call_args_list], [1, 2, 4])


if __name__ == "__main__":
    unittest.main()
