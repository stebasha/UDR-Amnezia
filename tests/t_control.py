"""Isolate a blocked AWG control client. Never signal router processes."""
import os
import sys
import tempfile
import time
from pathlib import Path
from unittest.mock import patch

root = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(root / "awg/web"))
with tempfile.TemporaryDirectory() as work:
    dd = Path(work)
    os.environ.update(DD=work, AWG_RUN=work, STATEF=str(dd / "awg-state"), AWG_SYSNET=work)
    import awgweb.core as core
    import awgweb.tools as tools

    (dd / "awg.env").write_text("MAIN=awgmain\nBACKUP=awgbackup\nTUNNELS_EXTRA=awgalt1\n")
    (dd / "awg-state").write_text("ACTIVE=awgbackup\nUPDATED=%d\n" % time.time())
    (dd / "main.conf").write_text("Address=x\nPrivateKey=x\nPublicKey=x\nEndpoint=x\n")
    stats = dd / "awgmain/statistics"
    stats.mkdir(parents=True)
    (stats / "rx_bytes").write_text("123")
    cli = dd / "awg"
    cli.write_text("""#!/bin/sh
case "$2" in
  all|awgmain) exec sleep 30 ;;
  awgbackup) echo "peer1 0"; echo "peer2 $(date +%s)" ;;
  awgalt1) echo "peer3 0" ;;
esac
""")
    cli.chmod(0o700)
    start = time.monotonic()
    ages = core.hs_all()
    assert time.monotonic() - start < 15
    assert ages["awgmain"] == -2 and ages["awgalt1"] == -1 and 0 <= ages["awgbackup"] < 15, ages
    print("OK real timeout, healthy peer and absent handshake remain distinct")
    with patch.object(tools, "run", return_value=(0, "")):
        assert tools.control_idle("awgmain")
        assert not tools.control_idle("awgbackup")
        with patch.object(tools, "active_tunnels", return_value=set()):
            assert not tools.control_idle("awgbackup")
        (dd / "awg-state-extra").write_text("ACTIVE=awgmain\n")
        assert not tools.control_idle("awgmain")
        (dd / "awg-state-extra").unlink()
    for reply in [(1, ""), (0, "default dev awgmain table 179"), (0, "10.0.0.0/8 dev awgmain")]:
        with patch.object(tools, "run", return_value=reply):
            assert not tools.control_idle("awgmain")
    print("OK active, extra route, static route and failed inspection protected")
    with patch.object(tools, "hs_all", return_value=ages), patch.object(tools, "control_owner", return_value=(99999999, "a")), \
            patch.object(tools, "now") as clock, patch.object(tools, "control_repair") as repair:
        for i, rx in enumerate(["123", "124", "124"]):
            (stats / "rx_bytes").write_text(rx)
            clock.return_value = 1800000000 + 60 * i
            tools.control_tick()
            assert repair.call_count == int(i == 2)
        repair.assert_called_once_with("awgmain", (99999999, "a"), "124")
        repair.side_effect = BlockingIOError()
        clock.return_value += 60
        tools.control_tick()
        assert repair.call_count == 2  # lock contention must not abort the monitoring pass
    with patch.object(tools, "control_idle", return_value=True), patch.object(tools, "control_owner", return_value=(99999999, "a")), \
            patch.object(tools, "hs_age", return_value=-2) as probe, patch.object(tools.os, "kill") as stop, \
            patch.object(tools, "up_tunnel", return_value=(0, "")) as up, patch.object(tools, "link_exists", return_value=True), \
            patch.object(tools, "run", return_value=(0, "")):
        def attempt():
            tools.control_repair("awgmain", (99999999, "a"), "124")
        import errno
        mark = dd / "awg-control-awgmain.last"
        with patch.object(os, "pidfd_open", side_effect=OSError(errno.ENOSYS, "unsupported"), create=True):
            tools.control_repair("awgmain", (99999999, "b"), "124")
            probe.return_value = -1
            attempt()
            probe.return_value = -2
            (stats / "rx_bytes").write_text("125")
            attempt()
            stop.assert_not_called()
            (stats / "rx_bytes").write_text("124")
            assert not mark.exists()
        pidfd = hasattr(os, "pidfd_open") and hasattr(tools.signal, "pidfd_send_signal")
        if pidfd:
            fd = os.open(os.devnull, os.O_RDONLY)
            with patch.object(os, "pidfd_open", return_value=fd), patch.object(tools.signal, "pidfd_send_signal") as send:
                attempt()
                send.assert_called_once_with(fd, tools.signal.SIGTERM)
                stop.assert_not_called()
                up.assert_not_called()  # a replacement interface is present
            try:
                os.fstat(fd)
            except OSError:
                pass
            else:
                raise AssertionError("pidfd leaked")
            mark.unlink()
        with patch.object(os, "pidfd_open", side_effect=OSError(errno.ENOSYS, "unsupported"), create=True), \
                patch.object(os, "listdir", return_value=[]):
            attempt()
            attempt()
        stop.assert_called_once_with(99999999, tools.signal.SIGTERM)
        up.assert_called_once_with("awgmain", timeout=40, locked=True)
    with patch.object(tools, "env", return_value={"AUTO_TUNE_RECOVERY": "yes"}), \
            patch.object(tools, "run") as command:
        Path(tools.RECOVERY_F).write_text('{"last":{"awgmain":"invalid"}}')
        tools.recovery_tick()
        command.assert_not_called()
    assert "AWG watchdog" in (dd / "failover.log").read_text()
    print("OK owner, traffic, repeated timeout, one targeted restart and cooldown")
