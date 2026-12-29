"""Apply app settings from Git to Cleanuparr, Bazarr, Jellyfin and qBittorrent.

Reads the merged settings (JSON) from SETTINGS_FILE and API keys and
credentials from the environment. A section without settings or without its
key is skipped. Only values that differ are written, and nothing that is not
listed is touched. Listed Jellyfin plugins are installed if missing, and
Jellyfin is restarted to load a new one when nothing is playing. With
DRY_RUN=true the changes are reported, not written.
"""

import http.cookiejar
import json
import os
import sys
import urllib.parse
import urllib.request
from collections import Counter
from functools import partial
from typing import Any, Callable

DRY_RUN = os.environ.get("DRY_RUN", "").lower() == "true"
TIMEOUT = 60
# Plugin installs download first; stays inside the Job's 300 s deadline.
INSTALL_TIMEOUT = 180

Json = Any
Form = list[tuple[str, str]]


def log(message: str) -> None:
    """Print one log line immediately."""
    print(message, flush=True)


class Client:
    """Small HTTP client with fixed headers and a cookie jar."""

    def __init__(self, base: str, headers: dict[str, str] | None = None) -> None:
        self.base = base.rstrip("/")
        self.headers = headers or {}
        self.opener = urllib.request.build_opener(
            urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar())
        )

    def call(
        self,
        method: str,
        path: str,
        body: Json = None,
        *,
        form: Form | None = None,
        timeout: int = TIMEOUT,
    ) -> Json:
        """Send a request; return the decoded JSON or text body, or None."""
        headers = dict(self.headers)
        data = None
        if form is not None:
            data = urllib.parse.urlencode(form).encode()
            headers["Content-Type"] = "application/x-www-form-urlencoded"
        elif body is not None:
            data = json.dumps(body).encode()
            headers["Content-Type"] = "application/json"
        request = urllib.request.Request(
            self.base + path, data=data, method=method, headers=headers
        )
        with self.opener.open(request, timeout=timeout) as response:
            raw = response.read()
        if not raw:
            return None
        try:
            return json.loads(raw)
        except ValueError:
            return raw.decode()


def differs(current: Json, desired: Json) -> bool:
    """Return True if any desired value is missing from or different in current."""
    if isinstance(desired, dict):
        if not isinstance(current, dict):
            return True
        return any(differs(current.get(key), value) for key, value in desired.items())
    return bool(current != desired)


def merged(current: Json, desired: Json) -> Json:
    """Return current with the desired values deep-merged over it."""
    if isinstance(desired, dict) and isinstance(current, dict):
        result = dict(current)
        for key, value in desired.items():
            result[key] = merged(current.get(key), value)
        return result
    return desired


def write(what: str, action: Callable[[], Json]) -> None:
    """Run a write, or only report it in dry-run mode."""
    if DRY_RUN:
        log(f"{what} (dry run, not written)")
        return
    action()
    log(what)


def sync_object(api: Client, label: str, path: str, desired: Json) -> None:
    """Merge desired values into a settings object that is read and written whole."""
    current = api.call("GET", path)
    if differs(current, desired):
        write(
            f"{label}: updated",
            partial(api.call, "PUT", path, merged(current, desired)),
        )
    else:
        log(f"{label}: unchanged")


def same_url(left: str | None, right: str) -> bool:
    """Compare two URLs, ignoring a trailing slash."""
    return (left or "").rstrip("/") == right.rstrip("/")


def sync_arr_instance(api: Client, app: str, desired: dict[str, Any]) -> None:
    """Create or update the Cleanuparr connection to one Sonarr or Radarr."""
    key = os.environ.get(f"{app.upper()}_API_KEY")
    if not key:
        log(f"cleanuparr {app}: no {app.upper()}_API_KEY, skipped")
        return
    want: dict[str, Any] = {"enabled": True, **desired}
    body = {**want, "apiKey": key}
    instances = api.call("GET", f"/api/configuration/{app}")["instances"]
    match = next((i for i in instances if i["name"] == desired["name"]), None)
    if match is None:
        write(
            f"cleanuparr {app}: connection created",
            partial(api.call, "POST", f"/api/configuration/{app}/instances", body),
        )
    elif not same_url(match["url"], want["url"]) or differs(
        match, {k: v for k, v in want.items() if k != "url"}
    ):
        write(
            f"cleanuparr {app}: connection updated",
            partial(
                api.call,
                "PUT",
                f"/api/configuration/{app}/instances/{match['id']}",
                body,
            ),
        )
    else:
        log(f"cleanuparr {app}: unchanged")


def sync_download_client(api: Client, desired: dict[str, Any]) -> None:
    """Create or update the Cleanuparr qBittorrent connection."""
    host = os.environ.get("QBIT_HOST")
    if not host:
        log("cleanuparr download client: no QBIT_HOST, skipped")
        return
    want: dict[str, Any] = {
        "enabled": True,
        "name": desired["name"],
        "typeName": desired["typeName"],
        "host": f"http://{host}:{desired.get('port', 8080)}",
        "username": os.environ.get("QBIT_USERNAME", ""),
    }
    body = {**want, "password": os.environ.get("QBIT_PASSWORD", "")}
    clients = api.call("GET", "/api/configuration/download_client")["clients"]
    match = next((c for c in clients if c["name"] == desired["name"]), None)
    if match is None:
        write(
            "cleanuparr download client: created",
            partial(api.call, "POST", "/api/configuration/download_client", body),
        )
    elif not same_url(match["host"], want["host"]) or differs(
        match, {k: v for k, v in want.items() if k != "host"}
    ):
        write(
            "cleanuparr download client: updated",
            partial(
                api.call,
                "PUT",
                f"/api/configuration/download_client/{match['id']}",
                body,
            ),
        )
    else:
        log("cleanuparr download client: unchanged")


def sync_stall_rules(api: Client, rules: list[dict[str, Any]]) -> None:
    """Create or update the listed stall rules, matched by name."""
    current = api.call("GET", "/api/queue-rules/stall")
    for rule in rules:
        label = f"cleanuparr stall rule '{rule['name']}'"
        match = next((r for r in current if r["name"] == rule["name"]), None)
        if match is None:
            write(
                f"{label}: created",
                partial(api.call, "POST", "/api/queue-rules/stall", rule),
            )
        elif differs(match, rule):
            path = f"/api/queue-rules/stall/{match['id']}"
            write(
                f"{label}: updated", partial(api.call, "PUT", path, merged(match, rule))
            )
        else:
            log(f"{label}: unchanged")


def sync_cleanuparr(cfg: dict[str, Any]) -> None:
    """Apply connections, the Queue Cleaner, stall rules and Seeker settings."""
    key = os.environ.get("CLEANUPARR_API_KEY")
    if not key:
        log(
            "cleanuparr: no CLEANUPARR_API_KEY (create the login, rerun arr-bootstrap), skipped"
        )
        return
    api = Client(cfg["url"], {"X-Api-Key": key})
    for app, desired in cfg.get("instances", {}).items():
        sync_arr_instance(api, app, desired)
    if "downloadClient" in cfg:
        sync_download_client(api, cfg["downloadClient"])
    if "queueCleaner" in cfg:
        sync_object(
            api,
            "cleanuparr queue cleaner",
            "/api/configuration/queue_cleaner",
            cfg["queueCleaner"],
        )
    if "stallRules" in cfg:
        sync_stall_rules(api, cfg["stallRules"])
    if "seeker" in cfg:
        sync_seeker(api, cfg["seeker"])


def sync_seeker(api: Client, desired: dict[str, Any]) -> None:
    """Apply Seeker settings; per-instance settings are matched by name."""
    path = "/api/configuration/seeker"
    current = api.call("GET", path)
    by_name = desired.get("instances", {})
    shared = {k: v for k, v in desired.items() if k != "instances"}
    known = {i["instanceName"] for i in current["instances"]}
    for name in sorted(set(by_name) - known):
        log(f"cleanuparr seeker: no instance named {name}, skipped")
    instances = [
        merged(i, by_name.get(i["instanceName"], {})) for i in current["instances"]
    ]
    if differs(current, shared) or instances != current["instances"]:
        body = {**merged(current, shared), "instances": instances}
        write("cleanuparr seeker: updated", partial(api.call, "PUT", path, body))
    else:
        log("cleanuparr seeker: unchanged")


def form_value(value: Any) -> str:
    """Format a value the way Bazarr's settings form expects."""
    if isinstance(value, bool):
        return "true" if value else "false"
    return str(value)


def sync_bazarr(cfg: dict[str, Any]) -> None:
    """Post changed Bazarr settings as dash-separated form keys."""
    key = os.environ.get("BAZARR_API_KEY")
    if not key:
        log("bazarr: no BAZARR_API_KEY, skipped")
        return
    api = Client(cfg["url"], {"X-API-KEY": key})
    current = api.call("GET", "/api/system/settings")
    form: Form = []
    changed = []
    for section, values in cfg.get("settings", {}).items():
        for name, value in values.items():
            if current.get(section, {}).get(name) == value:
                continue
            changed.append(f"{section}.{name}")
            for item in value if isinstance(value, list) else [value]:
                form.append((f"settings-{section}-{name}", form_value(item)))
    if form:
        write(
            f"bazarr: updated {', '.join(changed)}",
            partial(api.call, "POST", "/api/system/settings", form=form),
        )
    else:
        log("bazarr: unchanged")


def sync_jellyfin_repositories(api: Client, wanted: list[dict[str, str]]) -> None:
    """Add missing plugin repositories by URL and enable disabled ones."""
    repos = api.call("GET", "/Repositories") or []
    changed = []
    for want in wanted:
        have = next((r for r in repos if same_url(r.get("Url"), want["url"])), None)
        if have is None:
            repos.append({"Name": want["name"], "Url": want["url"], "Enabled": True})
            changed.append(want["name"])
        elif not have.get("Enabled"):
            have["Enabled"] = True
            changed.append(want["name"])
    if changed:
        write(
            f"jellyfin repositories: added or enabled {', '.join(changed)}",
            partial(api.call, "POST", "/Repositories", repos),
        )
    else:
        log("jellyfin repositories: unchanged")


def sync_jellyfin_plugins(api: Client, cfg: dict[str, Any]) -> None:
    """Install listed plugins that are missing, then restart to load them.

    The restart goes by Jellyfin's own state, so one lost to an error is
    retried on the next run. It is skipped while anything is playing, and
    for plugin updates (the old version is still listed): those load at
    Jellyfin's next restart. Enabling or disabling a listed plugin in the
    dashboard also gets a restart, and one uninstalled there comes back:
    remove it from the list first.
    """
    sync_jellyfin_repositories(api, cfg.get("repositories", []))
    wanted = {name.casefold(): name for name in cfg.get("plugins", [])}
    plugins = api.call("GET", "/Plugins") or []
    installed = {p["Name"].casefold() for p in plugins}
    new = [name for key, name in wanted.items() if key not in installed]
    for name in new:
        # Returns once the package is downloaded and unpacked.
        path = f"/Packages/Installed/{urllib.parse.quote(name, safe='')}"
        write(
            f"jellyfin plugin {name}: installed",
            partial(api.call, "POST", path, timeout=INSTALL_TIMEOUT),
        )
    if new and not DRY_RUN:
        plugins = api.call("GET", "/Plugins") or []
    copies = Counter(p["Id"] for p in plugins)
    pending = sorted(
        {
            p["Name"]
            for p in plugins
            if p["Name"].casefold() in wanted
            and p.get("Status") == "Restart"
            and copies[p["Id"]] == 1
        }
        | (set(new) if DRY_RUN else set())
    )
    if not pending:
        if not new:
            log("jellyfin plugins: unchanged")
        return
    playing = sum(
        1 for s in api.call("GET", "/Sessions") or [] if s.get("NowPlayingItem")
    )
    if playing:
        log(f"jellyfin: restart for {', '.join(pending)} deferred, {playing} playing")
    else:
        write(
            f"jellyfin: restarted to load {', '.join(pending)}",
            partial(api.call, "POST", "/System/Restart"),
        )


def sync_jellyfin(cfg: dict[str, Any]) -> None:
    """Merge Jellyfin configuration sections, then install listed plugins.

    Plugins come last because a new one restarts Jellyfin.
    """
    key = os.environ.get("JELLYFIN_API_KEY")
    if not key:
        log("jellyfin: no JELLYFIN_API_KEY (run seerr-bootstrap), skipped")
        return
    api = Client(cfg["url"], {"Authorization": f'MediaBrowser Token="{key}"'})
    for name, desired in cfg.get("configuration", {}).items():
        path = f"/System/Configuration/{name}"
        current = api.call("GET", path)
        if differs(current, desired):
            body = merged(current, desired)
            write(f"jellyfin {name}: updated", partial(api.call, "POST", path, body))
        else:
            log(f"jellyfin {name}: unchanged")
    sync_jellyfin_plugins(api, cfg)


def sync_qbittorrent(cfg: dict[str, Any]) -> None:
    """Apply qBittorrent preferences and category save paths."""
    host = os.environ.get("QBIT_HOST")
    if not host:
        log("qbittorrent: no QBIT_HOST, skipped")
        return
    base = f"http://{host}:{cfg.get('port', 8080)}"
    api = Client(base, {"Referer": base})
    login = [
        ("username", os.environ.get("QBIT_USERNAME", "")),
        ("password", os.environ.get("QBIT_PASSWORD", "")),
    ]
    # 5.x answers 204 (401 raises); older versions answer "Ok." or "Fails.".
    if api.call("POST", "/api/v2/auth/login", form=login) not in (None, "Ok."):
        raise ValueError("qBittorrent login failed")
    try:
        prefs = api.call("GET", "/api/v2/app/preferences")
        diff = {
            k: v for k, v in cfg.get("preferences", {}).items() if prefs.get(k) != v
        }
        if diff:
            write(
                f"qbittorrent: updated {', '.join(sorted(diff))}",
                partial(
                    api.call,
                    "POST",
                    "/api/v2/app/setPreferences",
                    form=[("json", json.dumps(diff))],
                ),
            )
        else:
            log("qbittorrent preferences: unchanged")
        categories = api.call("GET", "/api/v2/torrents/categories") or {}
        for name, path in cfg.get("categories", {}).items():
            form = [("category", name), ("savePath", path)]
            if name not in categories:
                endpoint = "createCategory"
            elif categories[name].get("savePath") != path:
                endpoint = "editCategory"
            else:
                continue
            write(
                f"qbittorrent category {name}: {endpoint}",
                partial(api.call, "POST", f"/api/v2/torrents/{endpoint}", form=form),
            )
    finally:
        api.call("POST", "/api/v2/auth/logout")


SECTIONS: dict[str, Callable[[dict[str, Any]], None]] = {
    "cleanuparr": sync_cleanuparr,
    "bazarr": sync_bazarr,
    "jellyfin": sync_jellyfin,
    "qbittorrent": sync_qbittorrent,
}


def main() -> int:
    """Sync every configured section; return 1 if any section failed."""
    with open(
        os.environ.get("SETTINGS_FILE", "/work/settings.json"), encoding="utf-8"
    ) as file:
        settings = json.load(file)
    failed = []
    for name, sync in SECTIONS.items():
        cfg = settings.get(name)
        if not cfg:
            log(f"{name}: no settings, skipped")
            continue
        try:
            sync(cfg)
        except (OSError, KeyError, TypeError, ValueError) as error:
            failed.append(name)
            log(f"{name}: FAILED: {error}")
    if DRY_RUN:
        log("dry run: nothing was written")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
