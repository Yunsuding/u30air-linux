# POSIX sh. The old Python panel and the Go panel share service and CLI paths.
# The IMS binary is present on both versions and is not a panel marker.
legacy_panel_check() (
    cd / || exit 1
    if [ -e opt/mu300/bin/u30air-panel ] || [ -L opt/mu300/bin/u30air-panel ]; then
        echo "Go panel detected. Use u30ctl from the computer." >&2
        exit 1
    fi
    for unit in etc/systemd/system/u30air-webui.service \
                etc/systemd/system/u30air-webui.service.d/*.conf \
                etc/systemd/system/mu300-vpn-subscriptions.service.d/u30air-merge.conf; do
        [ -e "$unit" ] || [ -L "$unit" ] || continue
        if [ ! -f "$unit" ] || grep -Eq '^[[:space:]]*ExecStart[[:space:]]*=.*/opt/mu300/bin/u30air-panel\b' "$unit"; then
            echo "Go panel or invalid service detected. Use u30ctl from the computer." >&2
            exit 1
        else
            [ "$?" -eq 1 ] || exit 1
        fi
    done
)

# A staged install.sh inherits descriptor 9 from deploy.py. Reuse the same
# open file description, so we neither unlock between steps nor lock twice.
legacy_panel_lock() {
    if [ ! "/proc/$$/fd/9" -ef "/run/u30air-deploy.lock" ]; then
        exec 9>>/run/u30air-deploy.lock
    fi
    if ! flock -n 9 || [ -e "/run/u30air-deploy.active" ] || [ -L "/run/u30air-deploy.active" ]; then
        echo "Another deployment or recovery is pending." >&2
        exit 1
    fi
    legacy_panel_check || exit 1
}
