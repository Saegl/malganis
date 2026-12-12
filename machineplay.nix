# MachinePlay: registry, backend, runner and web (server rendering) services,
# nginx vhosts and deploy scripts. The repos are cloned at /root/{backend,frontend,machineplay}; secrets
# live in /etc/machineplay, pushed by `just push-secrets`.
{pkgs, ...}: let
  # Public half of /etc/machineplay/registry-auth.key, which signs registry
  # tokens. In the store because the registry user can't read /etc/machineplay.
  # Rotate both together:
  #   openssl req -newkey rsa:2048 -nodes -keyout registry-auth.key \
  #     -x509 -days 3650 -out registry-auth.crt -subj "/CN=machineplay-registry-auth"
  registryAuthCert = pkgs.writeText "registry-auth.crt" ''
    -----BEGIN CERTIFICATE-----
    MIIDKTCCAhGgAwIBAgIULwbgrKndXKBpSpQBEDKdMFzf70MwDQYJKoZIhvcNAQEL
    BQAwJDEiMCAGA1UEAwwZbWFjaGluZXBsYXktcmVnaXN0cnktYXV0aDAeFw0yNjA2
    MDgxODM5MzdaFw0zNjA2MDUxODM5MzdaMCQxIjAgBgNVBAMMGW1hY2hpbmVwbGF5
    LXJlZ2lzdHJ5LWF1dGgwggEiMA0GCSqGSIb3DQEBAQUAA4IBDwAwggEKAoIBAQCk
    wjs/XRbhnYdxmZn662/vLLEfszRgqVyYrClbM+5H8tUiWgSMExZo/22lLO/8yFhK
    FVhN9Ll8/yLAK9oljUuPcFCxmbgb05SSeh9ZnvJ2NHV/BRlBNR6B8Gnv56pJmn7q
    DGgfH9uokGlv93c8ZA5lJvrYpdCgWEiRXUzkGsIPQzpUxVcKgkMNnEfS6fzfHOIN
    i8jdgrIXaZtZbU53RebIoybWMB7q3Ytaib0Aj7lT5vjbIN29868gUPcCM4JI30HW
    0fsYHiI4gu0E2jJyqA7GyH01CYa28iHYfCQGuSFsVo0bm9i6XDO47XNB2W6HF/xe
    Lt2qoMdkA/A/HKctfN99AgMBAAGjUzBRMB0GA1UdDgQWBBSIHlINeworG3A2ctV+
    kZZgwZ2VYzAfBgNVHSMEGDAWgBSIHlINeworG3A2ctV+kZZgwZ2VYzAPBgNVHRMB
    Af8EBTADAQH/MA0GCSqGSIb3DQEBCwUAA4IBAQAeyA+GfC530kUQsvv+SuyBoF+a
    qTuxYY2Xxg6UZuvAELh4A1w4Vyg6jTbHZnrPvZUWLSi5+ronN4RJUIRI4CXY6zh8
    HnAyjNFFgtxYXjHE6EGOeM2R1IWUd7PQVH0mvxV4eV12knUlwW5k4sSpUcd/Zu3X
    ZtlBqPSurvO35KNjx6UKGBvTF9mviwYSAlvz3UpmmTgNQux3E/oSTqIavSHrwx5I
    N+MY8KxEczuktxJAmzI/DeryqccpWThwqiHRj1RaviGr4uZ1zssdySXE1lzOL8jJ
    yt0lF8u5CmD0ZKH5x8qrxx5oC9+M/kDqSoLwG8Bwl28mpG0TrzSo8J/m2Lnw
    -----END CERTIFICATE-----
  '';

  backupDb = pkgs.writeShellScriptBin "backup-machineplay-db" ''
    set -euo pipefail
    set -a; . /etc/machineplay/backend.env; set +a
    umask 077
    dir=/var/backups/machineplay
    mkdir -p "$dir"
    out="$dir/$MONGO_DB-$(date +%F-%H%M%S).archive.gz"
    # The .part name keeps a failed dump out of the rotation.
    ${pkgs.mongodb-tools}/bin/mongodump --uri="$MONGO_URL/$MONGO_DB" \
      --archive="$out.part" --gzip --quiet
    mv "$out.part" "$out"
    ls -1 "$dir"/*.archive.gz | sort -r | tail -n +3 | xargs -r rm -v --
    echo "Backed up to $out"
  '';
in {
  # Pulls are public; pushes need a token from the backend's /registry/token.
  # The local runner pulls from 127.0.0.1:5000, which docker allows over HTTP.
  services.dockerRegistry = {
    enable = true;
    listenAddress = "127.0.0.1";
    port = 5000;
    # The backend deletes the manifests of deleted engines.
    enableDelete = true;
    # Reclaims unlinked blobs. A push racing it could lose a blob; re-push.
    enableGarbageCollect = true;
    garbageCollectDates = "weekly";
    extraConfig.auth.token = {
      realm = "https://api.machineplay.org/registry/token";
      service = "registry.machineplay.org";
      issuer = "machineplay-auth";
      rootcertbundle = "${registryAuthCert}";
    };
  };

  # systemd holds :8888, so a request made while the backend restarts waits
  # in the backlog instead of getting a 502.
  systemd.sockets.machineplay = {
    wantedBy = ["sockets.target"];
    listenStreams = ["127.0.0.1:8888"];
  };

  systemd.services.machineplay = {
    description = "Machineplay FastAPI app";
    requires = ["machineplay.socket"];
    after = ["network.target" "machineplay.socket"];
    wantedBy = ["multi-user.target"];
    serviceConfig = {
      WorkingDirectory = "/root/backend";
      # "-": starts before the secrets are pushed.
      EnvironmentFile = "-/etc/machineplay/backend.env";
      ExecStart = "${pkgs.uv}/bin/uv run --locked uvicorn app.main:app --fd 3 --timeout-graceful-shutdown 0";
      Restart = "always";
      RestartSec = 5;
    };
  };

  systemd.services.machineplay-runner = {
    description = "Machineplay runner (plays games via WS to local backend)";
    after = ["network.target" "machineplay.service"];
    wants = ["machineplay.service"];
    wantedBy = ["multi-user.target"];
    path = [pkgs.fastchess pkgs.docker];
    # A switch would wait out its drain, with the backend stopped beside it.
    # It takes the new unit when `machineplay`'s deploy restarts it.
    restartIfChanged = false;
    environment = {
      BACKEND_URL = "ws://127.0.0.1:8888/ws";
      MACHINEPLAY_REGISTRY = "127.0.0.1:5000";
      # What the 1 GB box spares beside Mongo, the backend and the web server:
      # two 512 MB engines once got mongod OOM-killed.
      ENGINE_MEMORY_MB = "256";
      # The runner logs via print(), block-buffered under systemd otherwise.
      PYTHONUNBUFFERED = "1";
    };
    serviceConfig = {
      WorkingDirectory = "/root/machineplay";
      # MP_TOKEN (the owner's token) and RUNNER_ID. Until it is pushed the
      # runner exits and systemd retries.
      EnvironmentFile = "-/etc/machineplay/runner.env";
      ExecStart = "${pkgs.uv}/bin/uv run machineplay runner";
      # SIGTERM drains the runner: it exits once its games end. Only uv gets it,
      # and forwards it; fastchess and the engines would die of it.
      KillMode = "mixed";
      TimeoutStopSec = "1h";
      Restart = "always";
      RestartSec = 5;
    };
  };

  systemd.services.machineplay-web = {
    description = "Machineplay frontend (React Router server rendering)";
    after = ["network.target" "machineplay.service"];
    wantedBy = ["multi-user.target"];
    path = [pkgs.nodejs_24];
    environment = {
      NODE_ENV = "production";
      HOST = "127.0.0.1";
      PORT = "3000";
      API_INTERNAL_URL = "http://127.0.0.1:8888";
      # ~125 MB RSS under load. V8's default young generation and glibc's
      # per-thread arenas took it past 210 MB, and MemoryMax would kill that.
      NODE_OPTIONS = "--max-old-space-size=96 --max-semi-space-size=2";
      MALLOC_ARENA_MAX = "2";
    };
    serviceConfig = {
      WorkingDirectory = "/root/frontend";
      ExecStart = "/root/frontend/node_modules/.bin/react-router-serve build/server/index.js";
      MemoryMax = "192M";
      # Engine games on the same cores win; nginx serves stale pages meanwhile.
      CPUWeight = 10;
      Nice = 10;
      Restart = "always";
      RestartSec = 5;
    };
  };

  services.nginx.virtualHosts."api.machineplay.org" = {
    enableACME = true;
    forceSSL = true;
    locations."/" = {
      proxyPass = "http://127.0.0.1:8888";
      proxyWebsockets = true;
    };
    # Link-preview boards; the backend's Cache-Control says how long.
    locations."/og/" = {
      proxyPass = "http://127.0.0.1:8888";
      extraConfig = ''
        proxy_cache mp;
        proxy_cache_lock on;
        add_header X-Cache $upstream_cache_status always;
      '';
    };
  };

  # Blobs are large and streamed: no body cap or buffering. The registry builds
  # upload URLs from the forwarded Host/proto.
  services.nginx.virtualHosts."registry.machineplay.org" = {
    enableACME = true;
    forceSSL = true;
    extraConfig = ''
      client_max_body_size 0;
      chunked_transfer_encoding on;
    '';
    locations."/" = {
      proxyPass = "http://127.0.0.1:5000";
      extraConfig = ''
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_request_buffering off;
        proxy_read_timeout 900s;
      '';
    };
  };

  # Renders are anonymous (the session cookie lives on api.machineplay.org), so
  # one cached copy per URL serves everyone; a cookie on .machineplay.org would
  # need proxy_no_cache on it. Loaders set each page's lifetime with
  # X-Accel-Expires; stale copies are served while Node re-renders or is down.
  services.nginx.appendHttpConfig = ''
    proxy_cache_path /var/cache/nginx/mp keys_zone=mp:10m max_size=1g inactive=7d use_temp_path=off;
  '';

  services.nginx.virtualHosts."machineplay.org" = {
    enableACME = true;
    forceSSL = true;
    root = "/var/www/machineplay/client";
    locations."/" = {
      proxyPass = "http://127.0.0.1:3000";
      extraConfig = ''
        proxy_cache mp;
        proxy_cache_valid 200 404 10s;
        proxy_cache_use_stale error timeout updating http_500 http_502 http_503;
        proxy_cache_background_update on;
        proxy_cache_lock on;
        proxy_hide_header Cache-Control;
        add_header Cache-Control "no-cache" always;
        add_header X-Cache $upstream_cache_status always;
      '';
    };
    # The backend builds the sitemap from Mongo; it must be on this host.
    locations."~ ^/sitemap(-[0-9]+)?\\.xml$" = {
      proxyPass = "http://127.0.0.1:8888";
      extraConfig = ''
        proxy_cache mp;
        proxy_cache_use_stale error timeout updating http_500 http_502 http_503;
        proxy_cache_background_update on;
        proxy_cache_lock on;
        add_header X-Cache $upstream_cache_status always;
      '';
    };
    # Vite hashes asset filenames.
    locations."/assets/" = {
      extraConfig = ''
        expires 1y;
        add_header Cache-Control "public, immutable";
      '';
    };
  };

  # Each repo's `just deploy` runs its script here.
  environment.systemPackages = with pkgs; [
    fastchess

    backupDb

    (writeShellScriptBin "deploy-machineplay-backend" ''
      set -euo pipefail
      # The backend editable-installs ../machineplay; they move together.
      cd /root/machineplay
      git pull
      cd /root/backend
      git pull
      set -a; . /etc/machineplay/backend.env; set +a
      migrate() { ${pkgs.uv}/bin/uv run --locked python -m app.migrate "$@"; }
      pending=$(migrate --pending)
      if [ -n "$pending" ]; then
        echo "Pending migrations:"
        echo "$pending"
        # Stopped so no code, old or new, reads half-migrated documents; the
        # socket too, or a request would start the backend again.
        systemctl stop machineplay.socket machineplay
        ${backupDb}/bin/backup-machineplay-db
        if ! migrate; then
          echo "Migration failed; machineplay stays stopped. See backend/migrations/README.md." >&2
          exit 1
        fi
      fi
      systemctl start machineplay.socket
      systemctl restart machineplay
      echo "Backend deployed successfully"
    '')

    (writeShellScriptBin "deploy-machineplay-frontend" ''
      set -euo pipefail
      cd /root/frontend
      test -d build.new || { echo "no build.new: run just deploy in frontend/"; exit 1; }
      git pull
      # Without the flag pnpm asks before purging dev deps, and fails with no TTY.
      pnpm install --prod --frozen-lockfile --config.confirmModulesPurge=false
      rm -rf build
      mv build.new build
      # No --delete: open tabs and cached pages still load the previous build's
      # chunks. Each build rewrites its own files, so only old builds' age out.
      mkdir -p /var/www/machineplay
      rsync -a build/client/ /var/www/machineplay/client/
      find /var/www/machineplay/client -type f -mtime +7 -delete
      systemctl restart machineplay-web
      rm -rf /var/cache/nginx/mp/*
      echo "Frontend deployed successfully"
    '')

    (writeShellScriptBin "deploy-machineplay-cli" ''
      set -e
      cd /root/machineplay
      git pull
      # The old runner finishes its games first; `just logs` shows when.
      systemctl restart --no-block machineplay-runner
      echo "Runner (cli) deployed: it restarts once its games end"
    '')
  ];
}
