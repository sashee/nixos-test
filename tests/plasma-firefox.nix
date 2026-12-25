# `user` (required): the already-configured desktop user whose session is
# exercised — "demo" for the generic stack (with qemuDemoUserModule), or the
# host's real user when commonDesktopModule is a host config (then
# qemuDemoUserModule stays null; the host provides its own autologin).
{ nixpkgs, pkgs, commonDesktopModule, qemuDemoUserModule ? null, stateVersion, user }:

let
  testHttpServer = pkgs.writeText "plasma-firefox-http-server.py" ''
    import http.server
    import pathlib
    import socketserver


    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            markers = {
                "/firefox.html": "/tmp/request-firefox",
                "/lo-real.html": "/tmp/request-lo-real",
                "/lo-wrapped.html": "/tmp/request-lo-wrapped",
                "/lo-desktop.html": "/tmp/request-lo-desktop",
            }
            if self.path in markers:
                pathlib.Path(markers[self.path]).touch()

            body = b"<!doctype html><title>NixOS VM test</title><h1>HTTP request received</h1>"
            self.send_response(200)
            self.send_header("Content-Type", "text/html")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, format, *args):
            pass


    class Server(socketserver.TCPServer):
        allow_reuse_address = True


    with Server(("127.0.0.1", 8000), Handler) as server:
        pathlib.Path("/tmp/test-http-ready").touch()
        server.serve_forever()
  '';
in
nixpkgs.lib.nixos.runTest {
  name = "plasma-firefox";
  hostPkgs = pkgs;
  globalTimeout = 300;

  nodes.machine = {
    imports = [ commonDesktopModule ]
      ++ nixpkgs.lib.optional (qemuDemoUserModule != null) qemuDemoUserModule;

    networking.hostName = "plasma-firefox-test";
    common.autoUpgrade.enable = false;
    common.monitoring.enable = false;
    common.irohSsh.enable = false;
    system.stateVersion = stateVersion;

    services.displayManager.defaultSession = "plasma";
  };

  testScript = ''
    machine.start()
    machine.wait_for_unit("graphical.target")
    machine.wait_until_succeeds("pgrep -u ${user} plasmashell")
    machine.wait_until_succeeds("pgrep -u ${user} kwin_wayland")
    uid = machine.succeed("id -u ${user}").strip()
    # The socket name is the compositor's choice (Plasma 6.8 opens wayland-1, earlier releases
    # wayland-0), so take it from the session's own environment rather than hardcoding it.
    # Retried: Plasma imports WAYLAND_DISPLAY into the user manager during startup.
    wayland_display = machine.wait_until_succeeds(
        "systemctl --user -M ${user}@ show-environment | grep '^WAYLAND_DISPLAY=' | cut -d= -f2-"
    ).strip()
    machine.screenshot("plasma-desktop")

    machine.succeed("rm -f /tmp/test-http-ready /tmp/request-firefox /tmp/request-lo-real /tmp/request-lo-wrapped /tmp/request-lo-desktop")
    machine.succeed("systemd-run --unit test-http-server ${pkgs.python3}/bin/python3 ${testHttpServer}")
    machine.wait_for_unit("test-http-server.service")
    machine.wait_until_succeeds("test -e /tmp/test-http-ready")
    machine.succeed("curl --fail http://127.0.0.1:8000/firefox.html")

    machine.succeed("su - ${user} -c 'firefox --headless --screenshot /tmp/firefox-page.png http://127.0.0.1:8000/firefox.html >/tmp/firefox.log 2>&1'")
    machine.succeed("test -s /tmp/firefox-page.png")
    machine.copy_from_machine("/tmp/firefox-page.png")

    machine.succeed("rm -rf /tmp/lo-real-profile /tmp/lo-wrapped-profile /tmp/lo-real-out /tmp/lo-wrapped-out")
    machine.succeed("mkdir -p /tmp/lo-real-out /tmp/lo-wrapped-out")
    machine.succeed("${pkgs.coreutils}/bin/timeout 60 ${pkgs.libreoffice}/bin/libreoffice --headless -env:UserInstallation=file:///tmp/lo-real-profile --convert-to pdf --outdir /tmp/lo-real-out http://127.0.0.1:8000/lo-real.html || true")
    machine.wait_until_succeeds("test -e /tmp/request-lo-real")

    machine.succeed(f"su - ${user} -c 'XDG_RUNTIME_DIR=/run/user/{uid} ${pkgs.coreutils}/bin/timeout 30 /run/current-system/sw/bin/libreoffice --headless -env:UserInstallation=file:///tmp/lo-wrapped-profile --convert-to pdf --outdir /tmp/lo-wrapped-out http://127.0.0.1:8000/lo-wrapped.html || true'")
    machine.succeed("sleep 2")
    machine.fail("test -e /tmp/request-lo-wrapped")

    machine.succeed("pkill -u ${user} -f libreoffice || true")
    machine.succeed("rm -f /tmp/lo-desktop.log")
    machine.succeed(f"su - ${user} -c '(${pkgs.coreutils}/bin/env XDG_RUNTIME_DIR=/run/user/{uid} DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/{uid}/bus XDG_DATA_DIRS=/run/current-system/sw/share WAYLAND_DISPLAY={wayland_display} ${pkgs.coreutils}/bin/timeout 45 ${pkgs.gtk3}/bin/gtk-launch writer http://127.0.0.1:8000/lo-desktop.html >/tmp/lo-desktop.log 2>&1 || true) &'")
    # The launch reached LibreOffice with the URL, and from LibreOffice's network namespace the
    # test server refuses the connection (curl exit 7; nsenter failing because the pid is gone,
    # e.g. the first-start restart, retries instead of passing). rc is captured with `|| rc=$?`
    # because the driver runs commands under `set -e`. Checked on the process, not its output:
    # LibreOffice 26.2 (nixpkgs libreoffice-fresh) is built without SAL_LOG, so it no longer
    # prints the failed-fetch warning naming the URL that this used to grep for.
    machine.wait_until_succeeds(
        "pid=$(pgrep -u ${user} -n -f 'soffice[.]bin --writer http://127[.]0[.]0[.]1:8000/lo-desktop[.]html'); rc=0;"
        " nsenter --target $pid --net curl --silent --max-time 2 http://127.0.0.1:8000/probe || rc=$?;"
        " test $rc -eq 7",
        timeout=120,
    )
    machine.fail("test -e /tmp/request-lo-desktop")
    machine.succeed("pkill -u ${user} -f libreoffice || true")
  '';
}
