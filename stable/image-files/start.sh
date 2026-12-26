#!/bin/bash

# Fail fast
set -Eeuo pipefail

export DISPLAY=:0

# Clear previous lockfile/socket
rm -f /tmp/.X0-lock /tmp/.X11-unix/X0

# Start VNC server, then wait for its display socket before starting clients.
# Otherwise openbox or the Gateway can start before display :0 is ready
# (especially on slower hosts), leaving the container with a black VNC screen
# and IBC unable to find the login dialog.
if command -v Xvnc >/dev/null 2>&1; then
    Xvnc -SecurityTypes None -AlwaysShared=1 -geometry 1920x1080 :0 &
    XVNC_PID=$!

    for _ in $(seq 1 100); do
        if [[ -S /tmp/.X11-unix/X0 ]]; then
            break
        fi
        if ! kill -0 "$XVNC_PID" 2>/dev/null; then
            printf "Xvnc exited before display :0 was ready\n" >&2
            exit 1
        fi
        sleep 0.1
    done
    if [[ ! -S /tmp/.X11-unix/X0 ]]; then
        printf "Timed out waiting for Xvnc display :0\n" >&2
        exit 1
    fi
fi

# Start noVNC server
./noVNC/utils/novnc_proxy --vnc localhost:5900 &

# Start openbox
openbox &

# IB Gateway/TWS 10.50+ use Java 25 and a newer JavaFX/Java2D stack. Force
# software rendering because hardware OpenGL/Vulkan paths can fail or leave a
# black screen under Xvnc, especially when the container is privileged and can
# see the host GPU. Also pin the UI to English: IBC only recognises the English
# login dialog controls, and an unrecognised login window ends in exit code
# 1112 (LoginDialogDisplayTimeout).
JAVA_RENDER_OPTIONS="-Djava.awt.headless=false -Dprism.order=sw -Dsun.java2d.opengl=false -Duser.language=en -Duser.country=US"
export _JAVA_OPTIONS="${JAVA_RENDER_OPTIONS}${_JAVA_OPTIONS:+ ${_JAVA_OPTIONS}}"

# Start either TWS or IB Gateway
if [[ -z ${GATEWAY_OR_TWS:-} ]]; then
    # Start TWS by default if not specified
    GATEWAY_OR_TWS=tws
    command=
elif [[ ${GATEWAY_OR_TWS@L} = "gateway" ]]; then
    command='-g'
elif [[ ${GATEWAY_OR_TWS@L} = "tws" ]]; then
    command=
else
    printf "GATEWAY_OR_TWS must be either 'gateway' or 'tws': got '%s'\n" "$GATEWAY_OR_TWS"
    exit 1
fi

# Forward correct port with socat
if [[ ${GATEWAY_OR_TWS@L} = "gateway" ]]; then
    if [[ ${IBC_TradingMode:-live} = "live" ]]; then
        # IBGateway Live
        port=4001
    else
        # IBGateway Paper
        port=4002
    fi
elif [[ ${IBC_TradingMode:-live} = "live" ]]; then
    # TWS Live
    port=7496
else
    # TWS Paper
    port=7497
fi

printf "Listening for incoming API connections on %s\n" $port
socat -d -d TCP-LISTEN:8888,fork TCP:127.0.0.1:${port} &

# Hacky way to get the major version for IB Gateway/TWS
TWS_MAJOR_VERSION=$(ls ~/Jts/ibgateway/.)

# IB's installer records the location of the JRE it unpacked for its own use in
# .install4j/inst_jre.cfg. That extraction directory (…<pid>.dir) is deleted as
# soon as the installation finishes, so IBC can no longer find a Java
# installation at runtime (see issue #155). Point IBC at the JRE that ships
# with the Gateway/TWS installation instead.
java_path_args=()
if [[ -x ~/Jts/ibgateway/"${TWS_MAJOR_VERSION}"/jre/bin/java ]]; then
    java_path_args=("--java-path=$HOME/Jts/ibgateway/${TWS_MAJOR_VERSION}/jre/bin")
else
    printf "Warning: no JRE found at %s, falling back to IBC's own detection\n" \
        "$HOME/Jts/ibgateway/${TWS_MAJOR_VERSION}/jre/bin"
fi

# Override /opt/ibc/config.ini with environment variables
./replace.sh ~/ibc/config.ini

# --on2fatimeout was previously supplied by gatewaystart.sh/twsstart.sh,
# so we need to supply it here. The rest of the arguments can be read from
# the config.ini file.

exec /opt/ibc/scripts/ibcstart.sh "${TWS_MAJOR_VERSION}" $command \
    "--user=${USERNAME:-}" \
    "--pw=${PASSWORD:-}" \
    "--on2fatimeout=${TWOFA_TIMEOUT_ACTION:-restart}" \
    "--tws-settings-path=${TWS_SETTINGS_PATH:-}" \
    "${java_path_args[@]}"
