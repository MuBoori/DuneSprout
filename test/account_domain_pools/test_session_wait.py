from concurrent.futures import Future
import unittest
from unittest.mock import patch

from session_wait import wait_for_pair


def complete(status):
    future = Future()
    future.set_result((status, None, None))
    return future


@patch("session_wait.time.sleep", return_value=None)
class Wait(unittest.TestCase):
    def test_one_worker_accepts_the_entire_burst(self, pause):
        futures = [Future()] + [complete(503) for _ in range(7)]
        next_worker = Future()
        replies = iter([complete(503), next_worker])

        def waiting():
            self.assertLess(pause.call_count, 5, "second worker never got a request")
            return "2" if next_worker in futures else "1"

        wait_for_pair(futures, lambda: next(replies), waiting)
        self.assertEqual(len(futures), 10)

    def test_pending_requests_are_not_replaced(self, pause):
        observed = iter(["0", "1", "2"])
        wait_for_pair([Future(), Future()], lambda: self.fail("unneeded request"), lambda: next(observed))
        self.assertEqual(pause.call_count, 2)

    def test_unexpected_status_cannot_trigger_a_new_request(self, pause):
        for status in (303, 403, 429, 500):
            with self.subTest(status=status), self.assertRaisesRegex(AssertionError, "unexpected"):
                wait_for_pair([Future(), complete(status)], lambda: self.fail("resubmitted"), lambda: "1")

    def test_database_observation_remains_required(self, pause):
        with patch("session_wait.time.monotonic", side_effect=[0, 6]):
            with self.assertRaisesRegex(AssertionError, "database"):
                wait_for_pair([Future(), Future()], lambda: self.fail("resubmitted"), lambda: "1")

    def test_permanent_overload_is_bounded(self, pause):
        futures = [Future(), complete(503)]
        with self.assertRaisesRegex(AssertionError, "32 extra probes"):
            wait_for_pair(futures, lambda: complete(503), lambda: "1")
        self.assertEqual(len(futures), 34)


if __name__ == "__main__":
    unittest.main()
