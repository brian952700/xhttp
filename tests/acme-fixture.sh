#!/usr/bin/env bash
# CI ONLY: deterministic certificate installation adapter; never contacts a CA.
set -euo pipefail
mode= key= cert= reload= domain= home=
while (($#)); do
    case $1 in
        --upgrade|--install-cert|--remove|--issue|--renew|--cron) mode=$1; shift;;
        --key-file) key=$2; shift 2;;
        --fullchain-file) cert=$2; shift 2;;
        --reloadcmd) reload=$2; shift 2;;
        --home) home=$2; shift 2;;
        -d) domain=$2; shift 2;;
        --server) shift 2;;
        --keylength) keylength=$2; shift 2;;
        --auto-upgrade|--ecc|--standalone|--force) shift;;
        *) printf 'Unexpected fixture argument: %s\n' "$1" >&2; exit 1;;
    esac
done
case $mode in
    --upgrade) exit 0;;
    --cron)
        # Only the disposable fixture can be selected. Verify inherited locking
        # and call the actual reload command saved by --install-cert.
        [[ ${XY_CRON_LOCK:-0} == 1 && /proc/self/fd/9 -ef /run/xy/manager.lock ]]
        if flock -n /run/xy/manager.lock true; then exit 31; fi
        domain=ci.example.test
        dir=$home/${domain}_ecc
        [[ -f $dir/$domain.conf ]]
        install -m 0600 "$dir/key.pem" "/etc/xray-cert/staging/$domain/server.key"
        install -m 0600 "$dir/fullchain.cer" "/etc/xray-cert/staging/$domain/server.crt"
        reload=$(sed -n "s/^Le_ReloadCmd='\\(.*\\)'$/\\1/p" "$dir/$domain.conf")
        [[ $reload == "/usr/local/bin/xy --renew-reload $domain" ]]
        bash -c "$reload";;
    --remove) mv -- "$home/${domain}_ecc/$domain.conf" "$home/${domain}_ecc/$domain.conf.removed";;
    --issue)
        [[ ${keylength:-} == ec-384 ]] || { echo "Expected --keylength ec-384" >&2; exit 1; }
        if [[ $domain == new.example.test ]]; then
            mkdir -p "$home/${domain}_ecc"
            touch "$home/${domain}_ecc/$domain.conf"
        fi
        printf 'CI: public issuance intentionally unavailable\n' >&2; exit 1;;
    --renew)
        [[ -s "$home/${domain}_ecc/fullchain.cer" ]]
        # Real acme.sh copies renewed files and invokes its saved reload command.
        install -m 0600 "$home/${domain}_ecc/key.pem" "/etc/xray-cert/staging/$domain/server.key"
        install -m 0600 "$home/${domain}_ecc/fullchain.cer" "/etc/xray-cert/staging/$domain/server.crt";;
    --install-cert)
        install -m 0600 "$home/${domain}_ecc/key.pem" "$key"
        install -m 0600 "$home/${domain}_ecc/fullchain.cer" "$cert"
        conf=$home/${domain}_ecc/$domain.conf
        sed -i -E '/^Le_(RealKeyPath|RealFullChainPath|ReloadCmd|InstallCertSuccessTime)=/d' "$conf"
        printf "Le_RealKeyPath='%s'\nLe_RealFullChainPath='%s'\nLe_ReloadCmd='%s'\nLe_InstallCertSuccessTime='5'\n" \
            "$key" "$cert" "$reload" >> "$conf"
        if [[ $domain == wrong.example.test ]]; then printf "Le_Other='new'\n" >> "$conf"; fi
        bash -c "$reload";;
    *) exit 1;;
esac
