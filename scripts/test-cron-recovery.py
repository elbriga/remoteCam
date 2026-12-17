#!/usr/bin/env python3
"""Exercise cron recovery with fake ADB/HTTP; never contacts a real phone."""
import pathlib
import socket
import subprocess
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).with_name('timelapse-cron.sh')
SETUP = r'''
source "$1"
ESTADO="$2/state"
BACKUP="$2/photos"
TMP="$2/tmp"
mkdir -p "$ESTADO" "$BACKUP" "$TMP"
REMOTECAM_ADB_SERIAL=10.0.1.23:45678
sleep() { :; }
timeout() { shift 3; "$@"; }
adb() {
    printf '%s\n' "$*" >> "$ESTADO/adb-calls"
    case " $* " in
        *' get-state '*)
            if [[ -n "${ADB_WORKING_SERIAL:-}" && "$*" != "-s $ADB_WORKING_SERIAL get-state" ]]; then
                echo offline; return 1
            fi
            echo "${ADB_STATE:-device}" ;;
        *' mdns services '*) printf '%s\n' "${ADB_MDNS:-}" ;;
        *' devices '*) printf '%s\n' "${ADB_DEVICES:-}" ;;
        *' force-stop '*) if [[ "${ADB_STOP_FAIL:-0}" == 1 ]]; then return 124; fi; touch "$ESTADO/restarted" ;;
    esac
}
descobrir_portas_adb() {
    printf '%s\n' "$1" >> "$ESTADO/scan-calls"
    printf '%s\n' "${ADB_SCAN:-}"
}
curl() {
    local out='' url=''
    while (( $# )); do
        if [[ "$1" == http://* ]]; then url="$1"; fi
        if [[ "$1" == -o ]]; then out="$2"; shift; fi
        shift
    done
    if [[ "$url" == */health ]]; then
        if [[ "${HEALTH_TRANSPORT_FAIL:-0}" == 1 && ! -f "$ESTADO/restarted" ]]; then
            printf 000
            echo 'Connection timed out' >&2
            return 28
        fi
        if [[ "${HEALTH_ALWAYS_BAD:-0}" == 1 ||
              ( "${HEALTH_FAIL_FIRST:-0}" == 1 && ! -f "$ESTADO/restarted" ) ]]; then
            echo '{"ready":false,"busy":true}' > "$out"
        else
            echo '{"ready":true,"busy":false,"status":"ready"}' > "$out"
        fi
        printf 200
    elif [[ "$url" == */photo.jpg ]]; then
        if [[ -f "$ESTADO/restarted" ]]; then echo JPEG > "$out"; printf 200
        else echo '{"error":"timeout"}' > "$out"; printf '%s' "${CAPTURE_HTTP:-504}"; fi
    fi
}
jpeginfo() { [[ "$(cat "$2")" == JPEG ]]; }
'''


class RecoveryTests(unittest.TestCase):
    def test_real_scanner_finds_local_tcp_listener(self):
        with socket.socket() as listener:
            listener.bind(('127.0.0.1', 0))
            listener.listen()
            port = listener.getsockname()[1]
            self.assertTrue(30000 <= port <= 65535)
            result = subprocess.run(
                ['bash', '-c', 'source "$1"; descobrir_portas_adb 127.0.0.1',
                 'test', str(SCRIPT)], text=True, capture_output=True, timeout=65,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn(f'127.0.0.1:{port}', result.stdout.splitlines())

    def test_saves_authorized_port_and_prefers_cache_next_time(self):
        self.run_case(r'''
conectar_adb
[[ "$(cat "$ESTADO/adb-serial")" == 10.0.1.23:45678 ]]
[[ "$(stat -c %a "$ESTADO/adb-serial")" == 600 ]]
REMOTECAM_ADB_SERIAL=10.0.1.23:55555
: > "$ESTADO/adb-calls"
conectar_adb
[[ "$(head -n 1 "$ESTADO/adb-calls")" == 'connect 10.0.1.23:45678' ]]
[[ ! -f "$ESTADO/scan-calls" ]]
''')

    def test_stale_port_is_discovered_by_mdns_and_used_for_recovery(self):
        self.run_case(r'''
echo 10.0.1.23:44444 > "$ESTADO/adb-serial"
ADB_WORKING_SERIAL=10.0.1.23:56789
ADB_MDNS=$'other _adb-tls-connect._tcp. 10.0.1.99:56789\npair _adb-tls-pairing._tcp. 10.0.1.23:54321\nphone _adb-tls-connect._tcp. 10.0.1.23:56789'
reiniciar_app_adb teste
[[ "$(cat "$ESTADO/adb-serial")" == "$ADB_WORKING_SERIAL" ]]
grep -q -- "-s $ADB_WORKING_SERIAL shell am force-stop" "$ESTADO/adb-calls"
! grep -q 'connect 10.0.1.99' "$ESTADO/adb-calls"
! grep -q 'connect 10.0.1.23:54321' "$ESTADO/adb-calls"
[[ ! -f "$ESTADO/scan-calls" ]]
''')

    def test_uses_existing_connection_on_new_port(self):
        self.run_case(r'''
ADB_WORKING_SERIAL=10.0.1.23:56789
ADB_DEVICES=$'List of devices attached\n10.0.1.99:56789 device\n10.0.1.23:56789 device'
conectar_adb
[[ "$(cat "$ESTADO/adb-serial")" == "$ADB_WORKING_SERIAL" ]]
[[ ! -f "$ESTADO/scan-calls" ]]
''')

    def test_scan_validates_adb_and_never_saves_an_unauthorized_candidate(self):
        self.run_case(r'''
echo 10.0.1.23:44444 > "$ESTADO/adb-serial"
ADB_WORKING_SERIAL=10.0.1.23:56789
ADB_SCAN=$'10.0.1.23:43210\n10.0.1.23:56789'
conectar_adb
[[ "$(cat "$ESTADO/scan-calls")" == 10.0.1.23 ]]
[[ "$(cat "$ESTADO/adb-serial")" == "$ADB_WORKING_SERIAL" ]]
[[ "${ADB_ALVO[*]}" == "-s $ADB_WORKING_SERIAL" ]]
! grep -q force-stop "$ESTADO/adb-calls"
''')

    def test_failed_discovery_preserves_cache(self):
        self.run_case(r'''
echo 10.0.1.23:44444 > "$ESTADO/adb-serial"
ADB_STATE=unauthorized
ADB_SCAN=10.0.1.23:56789
! conectar_adb
[[ "$(cat "$ESTADO/adb-serial")" == 10.0.1.23:44444 ]]
[[ ${#ADB_ALVO[@]} == 0 ]]
''')

    def test_cache_from_other_ip_or_malformed_cache_is_ignored(self):
        self.run_case(r'''
for cached in '10.0.1.99:55555' '10.0.1.23:99999' '10.0.1.23:nope'; do
    echo "$cached" > "$ESTADO/adb-serial"
    : > "$ESTADO/adb-calls"
    conectar_adb
    [[ "$(head -n 1 "$ESTADO/adb-calls")" == 'connect 10.0.1.23:45678' ]]
done
''')

    def test_usb_and_empty_serial_do_not_use_network_discovery(self):
        self.run_case(r'''
for serial in 'usb-serial' ''; do
    REMOTECAM_ADB_SERIAL="$serial"
    conectar_adb
    [[ ! -f "$ESTADO/adb-serial" ]]
    [[ ! -f "$ESTADO/scan-calls" ]]
done
''')

    def test_serial_from_environment_is_preserved(self):
        result = subprocess.run(
            ['bash', '-c', 'REMOTECAM_ADB_SERIAL=10.0.1.23:56789; '
             'source "$1"; [[ "$REMOTECAM_ADB_SERIAL" == 10.0.1.23:56789 ]]',
             'test', str(SCRIPT)], text=True, capture_output=True, timeout=10,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def run_case(self, body):
        with tempfile.TemporaryDirectory() as directory:
            result = subprocess.run(
                ['bash', '-c', SETUP + '\n' + body, 'test', str(SCRIPT), directory],
                text=True, capture_output=True, timeout=10,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            return result.stdout

    def test_healthy_phone_is_not_restarted(self):
        self.run_case('verificar_conexao\n[[ ! -f "$ESTADO/adb-calls" ]]')

    def test_health_failure_restarts_and_waits_for_ready(self):
        output = self.run_case(r'''
HEALTH_FAIL_FIRST=1
verificar_conexao
[[ "$(grep -c force-stop "$ESTADO/adb-calls")" == 1 ]]
grep -q 'am start -W -n net.elbriga.remotecam/.MainActivity' "$ESTADO/adb-calls"
[[ -f "$ESTADO/diagnosticos-adb/logcat.txt" ]]
[[ "$(head -n 1 "$ESTADO/adb-calls")" == 'connect 10.0.1.23:45678' ]]
! reiniciar_app_adb segunda_tentativa
''')
        self.assertIn('ADB_RECUPERACAO_OK', output)

    def test_failed_recovery_has_no_restart_loop(self):
        self.run_case(r'''
HEALTH_ALWAYS_BAD=1
! verificar_conexao
! reiniciar_app_adb novamente
[[ "$(grep -c force-stop "$ESTADO/adb-calls")" == 1 ]]
''')

    def test_cooldown_survives_next_execution(self):
        self.run_case(r'''
reiniciar_app_adb teste
ADB_RECUPERACAO_USADA=0
! reiniciar_app_adb proximo_cron
[[ "$(grep -c force-stop "$ESTADO/adb-calls")" == 1 ]]
''')

    def test_disconnected_adb_does_not_stop_phone(self):
        self.run_case(r'''
ADB_STATE=unauthorized
! reiniciar_app_adb teste
! grep -q force-stop "$ESTADO/adb-calls"
[[ ! -f "$ESTADO/adb-ultimo-reinicio" ]]
''')

    def test_capture_retries_after_restart_and_keeps_error_response(self):
        self.run_case(r'''
capturar_foto TL slot_teste
[[ "$(find "$BACKUP" -name '*_TL_remotecam.jpg' | wc -l)" == 1 ]]
[[ "$(find "$BACKUP" -name '*.antes-adb' | wc -l)" == 1 ]]
[[ "$(grep -c force-stop "$ESTADO/adb-calls")" == 1 ]]
''')

    def test_http_timeout_recovers(self):
        output = self.run_case('HEALTH_TRANSPORT_FAIL=1\nverificar_conexao')
        self.assertIn('http=000 curl_rc=28', output)
        self.assertIn('ADB_RECUPERACAO_OK', output)

    def test_invalid_jpeg_also_recovers(self):
        self.run_case('CAPTURE_HTTP=200\ncapturar_foto TL slot_teste\n[[ -f "$ESTADO/restarted" ]]')

    def test_stop_timeout_does_not_start_or_repeat(self):
        self.run_case(r'''
ADB_STOP_FAIL=1
! reiniciar_app_adb teste
! grep -q 'am start' "$ESTADO/adb-calls"
[[ -f "$ESTADO/adb-ultimo-reinicio" ]]
ADB_RECUPERACAO_USADA=0
! reiniciar_app_adb novamente
[[ "$(grep -c force-stop "$ESTADO/adb-calls")" == 1 ]]
''')

    def test_recovery_can_be_disabled(self):
        self.run_case(r'''
REMOTECAM_ADB_RECUPERAR=0
! reiniciar_app_adb teste
[[ ! -f "$ESTADO/adb-calls" ]]
''')


if __name__ == '__main__':
    unittest.main()
