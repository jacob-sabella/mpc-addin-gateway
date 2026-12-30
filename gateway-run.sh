#!/bin/sh
# Started by mpc_gateway_addin.so each time MPC starts, as its own process (ADDIN_DIR = this folder, MPC_PID = MPC).
# Writes Caddy's config from mpc_gateway_addin.conf and the web services other addins declare in their addin.manifest,
# runs ./caddy, starts it again if it exits (waiting longer each time it fails quickly), keeps the start page's list
# current, reloads Caddy when the services or the device's addresses change, and stops it once MPC has exited.
# Plain POSIX sh: it runs in the device's BusyBox.
set -u
D=${ADDIN_DIR:?}
MPC=${MPC_PID:?}
cd "$D" || exit 1
umask 077
CONF=mpc_gateway_addin.conf
PIDFILE=caddy.pid
TAB=$(printf '\t')

# The last value of a key in a key=value file, without surrounding blanks or quotes ("" when it is missing).
kv() {   # file, key
    v=$(sed -n "s/^[[:space:]]*$2[[:space:]]*=//p" "$1" 2>/dev/null | tail -n 1)
    v=$(printf '%s' "$v" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//; s/^"\(.*\)"$/\1/')
    printf '%s' "$v"
}
conf() { kv "$CONF" "$1"; }
say() { echo "$(date '+%Y-%m-%d %H:%M:%S') gateway-run: $*" >> "$LOG"; }
isport() { case "$1" in ''|*[!0-9]*) return 1 ;; esac; [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }

LOG=$(conf log)
case "$LOG" in /*) ;; *) LOG=/dev/null ;; esac

BIND=$(conf bind); PORT=$(conf port); MEMORY=$(conf memory_mb); ADDINS=$(conf addins_dir)
FORWARD=$(conf forward); USERCFG=$(conf config); RESCAN=$(conf rescan_s)
case "$BIND" in 127.0.0.1|0.0.0.0) ;; *) [ -z "$BIND" ] || say "bind=$BIND: only 127.0.0.1 or 0.0.0.0; using 127.0.0.1"; BIND=127.0.0.1 ;; esac
isport "$PORT" || PORT=443
case "$MEMORY" in ''|*[!0-9]*) MEMORY=64 ;; esac
case "$RESCAN" in ''|*[!0-9]*) RESCAN=10 ;; esac
[ "$RESCAN" -ge 2 ] || RESCAN=2
case "$ADDINS" in /*) ;; *) ADDINS=${D%/*} ;; esac   # the folder that holds every addin's folder
ME=${D##*/}
[ "$PORT" = 443 ] && HOME_URL="https://{host}/" || HOME_URL="https://{host}:$PORT/"   # {host}: Caddy fills it in

# The device's name on the network: hostname= in the settings. The firmware sets its stock name (mpc-live-iii) at every
# boot, before MPC starts, so this sets yours again each time; systemd-resolved then answers for <name>.local. The stock
# name is kept in /run (gone at a reboot, as the change itself is), to go back to when the setting is emptied.
RUN=${MPC_GATEWAY_RUN:-/run}
STOCKFILE=$RUN/mpc-gateway-stock-hostname
NAME=$(conf hostname)
case "$NAME" in *[!a-z0-9-]*|-*|*-|localhost) say "hostname=$NAME: lower-case letters, digits and inner hyphens only; keeping the stock name"; NAME="" ;; esac
[ ${#NAME} -le 63 ] || { say "hostname: 63 characters at most; keeping the stock name"; NAME=""; }
CURRENT=$(hostname 2>/dev/null)
STOCK=$(cat "$STOCKFILE" 2>/dev/null); [ -n "$STOCK" ] || STOCK=$CURRENT
WANT=${NAME:-$STOCK}
if [ -n "$WANT" ] && [ "$WANT" != "$CURRENT" ]; then
    [ -s "$STOCKFILE" ] || printf '%s\n' "$STOCK" > "$STOCKFILE"
    if hostname "$WANT" 2>> "$LOG"; then
        [ ! -e "$RUN/hostname" ] || printf '%s\n' "$WANT" > "$RUN/hostname"
        say "host name set to $WANT (was $CURRENT)"
        [ -n "$NAME" ] || rm -f "$STOCKFILE"
    else
        say "couldn't set the host name to $WANT"
    fi
fi

# The user name and password: user= and password= in the settings (the settings page writes them), both mpc when empty
# or refused. Caddy is given only the password's bcrypt hash, made again when it changes (password.sum: its SHA-256).
USER_NAME=$(conf user)
case "$USER_NAME" in ''|*[!A-Za-z0-9._-]*) [ -z "$USER_NAME" ] || say "user=$USER_NAME: letters, digits, . _ - only; using mpc"; USER_NAME=mpc ;; esac
PASSWORD=$(conf password)
case "$PASSWORD" in *[[:space:]]*|*\"*|*\'*|*\\*)
    say "password: no spaces, quotes or backslashes; using the default, mpc"; PASSWORD="" ;;
esac
[ -n "$PASSWORD" ] || PASSWORD=mpc
DEFAULT_PW=0; [ "$PASSWORD" = mpc ] && DEFAULT_PW=1
rm -f password.txt   # 0.1.0 drafts made one; the default is mpc now

chmod 755 caddy gateway-settings 2>/dev/null   # the installer installs them 755; a copy through a FAT card may not have kept that
export GOMAXPROCS=1 GOMEMLIMIT="${MEMORY}MiB" HOME="$D" XDG_DATA_HOME="$D/xdg" XDG_CONFIG_HOME="$D/xdg"

SUM=$(printf '%s' "$PASSWORD" | sha256sum | cut -d' ' -f1)
if [ ! -s password.hash ] || [ "$(cat password.sum 2>/dev/null)" != "$SUM" ]; then
    # bcrypt cost 10: a wrong password costs Caddy one hash each time, so a cheaper hash keeps guessing from eating
    # the core MPC shares; a right one is cached after the first request.
    h=$(printf '%s' "$PASSWORD" | ./caddy hash-password --algorithm bcrypt --bcrypt-cost 10 2>> "$LOG")
    case "$h" in '$2'*) ;; *) say "caddy hash-password failed"; exit 1 ;; esac
    printf '%s\n' "$h" > password.hash.new && mv password.hash.new password.hash
    printf '%s\n' "$SUM" > password.sum.new && mv password.sum.new password.sum
    say "password hash made for user $USER_NAME"
fi
HASH=$(cat password.hash)

# The certificate authority people install. Its root signs one intermediate, limited to names and addresses found on a
# local network, and the root's key is then deleted: it is only ever in /tmp, which is memory on the devices. So what
# stays here (ca/int.key) can't make a certificate any browser accepts for another website. Made at the first start, or
# when the certificate page asks for a new one (the file new-ca). A gateway from before this keeps the authority Caddy
# made (data/pki/authorities/local, not limited), which people may have installed, until then. Without openssl, Caddy
# makes its own too. Fixed dates: the clock can be wrong at a first start.
CADIR=$D/ca
OLDROOT=$D/data/pki/authorities/local/root.crt
make_ca() {
    command -v openssl > /dev/null || { say "no openssl here: Caddy makes the certificate authority, not limited to local names"; return 1; }
    t=$(mktemp -d /tmp/mpc-gateway-ca.XXXXXX) || return 1
    h=$(hostname 2>/dev/null); case "$h" in ''|*[!A-Za-z0-9-]*) h=mpc ;; esac
    id=$(openssl rand -hex 2 2>> "$LOG")
    caname="MPC Gateway $(printf '%.40s' "$h") $id"
    { echo "$h"; echo "$STOCK"; } | grep -v '[^A-Za-z0-9-]' | grep . | sort -u > "$t/names"
    {
        cat <<'EOF'
[ca]
default_ca=d
[d]
dir=.
new_certs_dir=.
database=index
serial=serial
default_md=sha256
policy=p
unique_subject=no
[p]
commonName=supplied
[req]
distinguished_name=dn
prompt=no
[dn]
CN=x
[root]
basicConstraints=critical,CA:TRUE
keyUsage=critical,keyCertSign,cRLSign
subjectKeyIdentifier=hash
[int]
basicConstraints=critical,CA:TRUE,pathlen:0
keyUsage=critical,keyCertSign,cRLSign
extendedKeyUsage=serverAuth
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid
nameConstraints=critical,@nc
[nc]
permitted;IP.1=127.0.0.0/255.0.0.0
permitted;IP.2=10.0.0.0/255.0.0.0
permitted;IP.3=172.16.0.0/255.240.0.0
permitted;IP.4=192.168.0.0/255.255.0.0
permitted;IP.5=169.254.0.0/255.255.0.0
permitted;IP.6=100.64.0.0/255.192.0.0
permitted;DNS.1=local
permitted;DNS.2=localhost
EOF
        i=3; while read -r n; do echo "permitted;DNS.$i=$n"; i=$((i + 1)); done < "$t/names"
    } > "$t/cnf"
    if (
        set -e
        cd "$t"; : > index; openssl rand -hex 16 > serial
        for k in root int; do
            openssl ecparam -name prime256v1 -genkey -noout -out $k.key
            [ $k = root ] && cn=$caname || cn="$caname device"
            openssl req -new -config cnf -key $k.key -subj "/CN=$cn" -out $k.csr
        done
        dates="-startdate 20260101000000Z -enddate 20460101000000Z"
        openssl ca -batch -notext -config cnf -selfsign -keyfile root.key -in root.csr -out root.crt -extensions root $dates
        openssl ca -batch -notext -config cnf -cert root.crt -keyfile root.key -in int.csr -out int.crt -extensions int $dates
    ) >> "$LOG" 2>&1 && [ -s "$t/root.crt" ] && [ -s "$t/int.crt" ] &&
        rm -rf "$CADIR.new" && mkdir "$CADIR.new" && cp "$t/root.crt" "$t/int.crt" "$t/int.key" "$t/names" "$CADIR.new/" &&
        printf '%s\n' "$caname" > "$CADIR.new/name"; then
        rm -rf "$t" "$CADIR"
        mv "$CADIR.new" "$CADIR"
        # the old authority's key, and the certificates signed with it, which Caddy would go on using
        rm -rf "$D/data/pki/authorities/local" "$D/data/certificates/local"
        say "made the certificate authority $caname"
    else
        rm -rf "$t" "$CADIR.new"
        say "couldn't make a certificate authority"
        return 1
    fi
}
if [ -z "$USERCFG" ]; then
    if [ -e new-ca ] || { [ ! -s "$CADIR/root.crt" ] && [ ! -s "$OLDROOT" ]; }; then make_ca; fi
fi
rm -f new-ca
LIMITED=0; [ -z "$USERCFG" ] && [ -s "$CADIR/root.crt" ] && LIMITED=1
# Whether the limited authority may sign for a name or address. The others (a public address, a name made up since)
# get a certificate from a second authority nobody installs: the browser warns, and can be clicked past.
within() {
    [ $LIMITED = 1 ] || return 0
    case "$1" in
        localhost|*.local|127.*|10.*|192.168.*|169.254.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*) return 0 ;;
        100.6[4-9].*|100.[7-9][0-9].*|100.1[01][0-9].*|100.12[0-7].*) return 0 ;;
    esac
    grep -qxF -- "$1" "$CADIR/names"
}

# The names the gateway answers to, each with its own certificate from the authority: the device itself, and with
# bind=0.0.0.0 every IPv4 address it has now, its host name and <name>.local, and the same for its stock name (which
# other devices may remember for a while after a change).
hosts() {
    echo 127.0.0.1; echo localhost
    [ "$BIND" = 0.0.0.0 ] || return 0
    { ip -4 -o addr show 2>/dev/null | sed -n 's/.* inet \([0-9.]*\)\/.*/\1/p'
      [ -n "$(command -v ip)" ] || ifconfig 2>/dev/null | sed -n 's/.*inet addr:\([0-9.]*\).*/\1/p; s/.*inet \([0-9.]*\) .*/\1/p'
    } | grep -v '^127\.' | sort -u
    { hostname 2>/dev/null; echo "$STOCK"; } | awk 'NF && !seen[$0]++' | while read -r n; do
        case "$n" in localhost|*[!A-Za-z0-9-]*) ;; *) echo "$n"; echo "$n.local" ;; esac
    done
}
# The sites for a port, all with the same content, the snippet $2: the hosts the authority may sign for, then the rest.
sites() {   # port, snippet
    s="" o=""
    for h in $HOSTS; do
        if within "$h"; then s="$s${s:+, }https://$h:$1"; else o="$o${o:+, }https://$h:$1"; fi
    done
    echo "$s {"
    echo "	tls internal"
    echo "	import $2"
    echo "}"
    [ -n "$o" ] || return 0
    echo "$o {"
    echo "	tls {"
    echo "		issuer internal {"
    echo "			ca unlimited"
    echo "		}"
    echo "	}"
    echo "	import $2"
    echo "}"
}

# The web services other addins declare in their addin.manifest (docs/ADDINS.md in mpc-vst-plugins):
#   ADDIN_WEB_PORT=6760          its web server, on 127.0.0.1
#   ADDIN_WEB_PORT_SETTING=port  optional: the key in its settings file (ADDIN_CONF) that overrides the port
#   ADDIN_WEB_PATH=/files/       optional: it works under this path of the gateway; without it, the gateway gives it a
#                                port of its own, ADDIN_WEB_PORT + 10000 (or the next free one above)
# Only these keys, ADDIN_NAME and ADDIN_CONF are read, with sed: another addin's manifest is never run. One line per
# service, tab separated: id, name, port, path ("-" for none), gateway port ("-" for a path). Sorted by id.
services() {
    taken=" $PORT "
    for fw in $FORWARD; do taken="$taken${fw##*:} "; done
    for m in "$ADDINS"/*/addin.manifest; do
        [ -f "$m" ] || continue
        dir=${m%/addin.manifest}; id=${dir##*/}
        [ "$id" != "$ME" ] || continue
        case "$id" in *[!A-Za-z0-9_-]*) continue ;; esac
        p=$(kv "$m" ADDIN_WEB_PORT)
        [ -n "$p" ] || continue
        isport "$p" || { say "$id: ADDIN_WEB_PORT=$p is not a port, left out"; continue; }
        s=$(kv "$m" ADDIN_WEB_PORT_SETTING); c=$(kv "$m" ADDIN_CONF)
        if [ -n "$s" ]; then
            case "$s$c" in *[!A-Za-z0-9._-]*|.*) say "$id: odd ADDIN_WEB_PORT_SETTING or ADDIN_CONF, ignored" ;; *)
                q=$(kv "$dir/$c" "$s")
                if [ -n "$q" ]; then isport "$q" && p=$q || say "$id: $s=$q in $c is not a port, using $p"; fi ;;
            esac
        fi
        path=$(kv "$m" ADDIN_WEB_PATH)
        case "$path" in
            '') path=- ;;
            /settings/*|/certificate/*) say "$id: ADDIN_WEB_PATH=$path is the gateway's own; a port of its own instead"; path=- ;;
            /*/) case "$path" in *//*|*[!A-Za-z0-9/._~-]*|*/./*|*/../*) say "$id: ADDIN_WEB_PATH=$path refused"; path=- ;; esac ;;
            *) say "$id: ADDIN_WEB_PATH must start and end with /, ignored"; path=- ;;
        esac
        name=$(kv "$m" ADDIN_NAME | tr -d '\t<>&"{}\\')
        [ -n "$name" ] || name=$id
        echo "$id$TAB$name$TAB$p$TAB$path"
    done | sort | while IFS="$TAB" read -r id name p path; do
        g=-
        if [ "$path" = - ]; then
            g=$((p + 10000))
            while [ $g -le 65535 ] && case "$taken" in *" $g "*) true ;; *) false ;; esac; do g=$((g + 1)); done
            [ $g -le 65535 ] || { say "$id: no free gateway port above $p, left out"; continue; }
            taken="$taken$g "
        fi
        echo "$id$TAB$name$TAB$p$TAB$path$TAB$g"
    done
}
# Your own ports in front of local servers, from forward= (name:local_port:gateway_port ...).
forwards() {
    seen=" $PORT "
    for fw in $FORWARD; do
        IFS=: read -r n a g <<EOF
$fw
EOF
        case "$n" in ''|*[!a-z0-9-]*) say "forward $fw: not name:port:port, skipped"; continue ;; esac
        isport "$a" && isport "$g" || { say "forward $fw: not name:port:port, skipped"; continue; }
        case "$seen" in *" $g "*) say "forward $fw: port $g is taken, skipped"; continue ;; esac
        seen="$seen$g "
        echo "$n $a $g"
    done
}
# Your own routes: routes.d/*.caddy here, Caddyfile directives inside the gateway's site, behind its password.
SKIP=" "
routes() {
    for f in "$D"/routes.d/*.caddy; do
        [ -f "$f" ] || continue
        case "$f" in *[!A-Za-z0-9/._-]*) say "route $f: odd characters in its path, skipped"; continue ;; esac
        case "$SKIP" in *" $f "*) continue ;; esac
        echo "$f"
    done
}

# Whether something listens on 127.0.0.1 or every address at a port: the kernel's socket tables, nothing sent to it.
listening() {   # port
    hx=$(printf '%04X' "$1")
    awk -v p=":$hx" '$4 == "0A" && substr($2, length($2) - 4) == p {
            a = substr($2, 1, length($2) - 5)
            if (a == "0100007F" || a == "00000000" || a == "00000000000000000000000000000000" ||
                a == "00000000000000000000000001000000" || a == "0000000000000000FFFF00000100007F") { f = 1; exit }
        } END { exit !f }' /proc/net/tcp /proc/net/tcp6 2>/dev/null
}

auth() {
    echo "	basic_auth {"
    echo "		$USER_NAME $HASH"
    echo "	}"
}
# Every request passed on carries the logged-in user in X-MPC-Gateway-User (a value a client sent is replaced), so an
# addin listening on the device only can take the gateway's login instead of asking again (FileBrowser: gateway_login=1).
proxy() {   # indent, port
    echo "$1reverse_proxy 127.0.0.1:$2 {"
    echo "$1	header_up Host 127.0.0.1:$2"
    echo "$1	header_up X-MPC-Gateway-User {http.auth.user.id}"
    echo "$1}"
}
# Caddy's config: $1 = the file to write, $2 = your routes to put in it.
write_caddyfile() {
    {
        echo "# Written by gateway-run.sh from $CONF and the addins' manifests: edits here are lost."
        echo "# To run Caddy with a Caddyfile of your own, set config=/path/to/it there."
        echo "{"
        echo "	admin unix/$D/admin.sock"
        echo "	storage file_system $D/data"
        echo "	skip_install_trust"
        echo "	auto_https disable_redirects"
        echo "	persist_config off"
        # How long Caddy waits for open requests when it stops. Without it, for as long as they last, and the live stream
        # of an open page never ends when its service runs on without MPC. A reload doesn't cut the streams.
        echo "	grace_period 1s"
        [ "$BIND" = 127.0.0.1 ] && echo "	default_bind 127.0.0.1"
        echo "	servers {"
        echo "		protocols h1 h2"
        echo "	}"
        echo "	log {"
        echo "		level WARN"
        echo "	}"
        if [ $LIMITED = 1 ]; then
            echo "	pki {"
            echo "		ca local {"
            echo "			name \"$(cat "$CADIR/name")\""
            echo "			root {"
            echo "				cert $CADIR/root.crt"
            echo "			}"
            echo "			intermediate {"
            echo "				cert $CADIR/int.crt"
            echo "				key $CADIR/int.key"
            echo "			}"
            echo "		}"
            for h in $HOSTS; do within "$h" || { echo "		ca unlimited {"; echo "			name \"MPC Gateway (do not install)\""; echo "		}"; break; }; done
            echo "	}"
        fi
        echo "}"
        echo ""
        echo "(front) {"
        auth
        echo "	# the settings page's backend (gateway-settings, on a socket in this folder)"
        echo "	handle /settings/api {"
        echo "		reverse_proxy unix/$D/settings.sock"
        echo "	}"
        echo "	redir /settings /settings/"
        echo "	rewrite /settings/ /settings.html"
        echo "	redir /certificate /certificate/"
        echo "	rewrite /certificate/ /certificate.html"
        echo "	header /root.crt Content-Type application/x-x509-ca-cert"
        echo "	header /mpc-gateway.mobileconfig Content-Type application/x-apple-aspen-config"
        printf '%s\n' "$SERVICES" | while IFS="$TAB" read -r id name p path g; do
            [ -n "$id" ] && [ "$path" != - ] || continue
            echo "	# $id"
            echo "	redir ${path%/} $path"
            echo "	handle $path* {"
            proxy "		" "$p"
            echo "	}"
        done
        for f in $2; do echo "	import $f"; done
        echo "	handle_errors 502 {"
        echo "		respond \"That service isn't running on this device right now. Start page: $HOME_URL\" 502"
        echo "	}"
        echo "	handle {"
        echo "		root * $D/www"
        echo "		file_server"
        echo "	}"
        echo "}"
        sites "$PORT" front
        { printf '%s\n' "$SERVICES" | while IFS="$TAB" read -r id name p path g; do
            [ -n "$id" ] && [ "$g" != - ] && echo "$id$TAB$name$TAB$p$TAB$g"
          done; forwards | while read -r n a g; do echo "$n$TAB$n$TAB$a$TAB$g"; done; } |
        while IFS="$TAB" read -r n name a g; do
            echo ""
            echo "# $n"
            echo "(port$g) {"
            auth
            proxy "	" "$a"
            echo "	handle_errors 502 {"
            echo "		respond \"$name isn't running on this device right now. Start page: $HOME_URL\" 502"
            echo "	}"
            echo "}"
            sites "$g" "port$g"
        done
    } > "$1.new" && mv "$1.new" "$1"
}
valid() { ./caddy validate --config "$1" --adapter caddyfile > /dev/null 2>> "$LOG"; }

js() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }
item() {   # name, up (true/false), path, gateway port: one row of the start page (names hold no < > & " by now)
    if [ "$2" = true ]; then c=up n=""; else c=down n="not running · "; fi
    if [ -n "$3" ]; then echo "<li class=\"$c\"><span class=\"dot\"></span><a class=\"name\" href=\"$3\">$1</a><small>$n$3</small></li>"
    else echo "<li class=\"$c\"><span class=\"dot\"></span><a class=\"name\" data-port=\"$4\" href=\"#\">$1</a><small>${n}port $4</small></li>"; fi
}
# services.json and the start page: each declared service and your forwards, with whether it is listening now. Both
# are written again only when something in them changed.
write_status() {
    : > www/items.new
    {
        echo '{"host":"'"$(js "$(hostname 2>/dev/null)")"'","services":['
        sep=""
        printf '%s\n' "$SERVICES" | { while IFS="$TAB" read -r id name p path g; do
            [ -n "$id" ] || continue
            listening "$p" && up=true || up=false
            [ "$path" = - ] && path=""; [ "$g" = - ] && g=0
            printf '%s{"id":"%s","name":"%s","port":%s,"path":"%s","gateway_port":%s,"up":%s}\n' \
                "$sep" "$id" "$(js "$name")" "$p" "$path" "$g" "$up"
            item "$name" "$up" "$path" "$g" >> www/items.new
            sep=,
        done
        forwards | while read -r n a g; do
            listening "$a" && up=true || up=false
            printf '%s{"id":"%s","name":"%s","port":%s,"path":"","gateway_port":%s,"up":%s,"forward":true}\n' \
                "$sep" "$n" "$n" "$a" "$g" "$up"
            item "$n" "$up" "" "$g" >> www/items.new
            sep=,
        done; }
        echo ']}'
    } > www/services.json.new
    publish_ca
    if [ -f www/services.json ] && [ -f www/index.html ] && [ "$(cat www/services.json.new)" = "$(cat www/services.json)" ]; then
        rm -f www/services.json.new www/items.new
        return 0
    fi
    mv www/services.json.new www/services.json
    [ -s www/items.new ] || echo '<li class="empty">No addin declares a web service yet.</li>' > www/items.new
    write_page www/items.new
    rm -f www/items.new
}

# The certificate authority to install, as www/root.crt and the certificate page, when it changed (Caddy makes its own
# only once it runs, so this is looked at again with the start page).
publish_ca() {
    root=$OLDROOT; [ $LIMITED = 1 ] && root=$CADIR/root.crt
    [ -s "$root" ] || return 0
    cmp -s "$root" www/root.crt && [ -s www/certificate.html ] && return 0
    if [ $LIMITED = 1 ]; then caname=$(cat "$CADIR/name"); else caname="Caddy Local Authority"; fi
    cp -f "$root" www/root.crt.new && mv www/root.crt.new www/root.crt
    write_profile "$caname" > www/mpc-gateway.mobileconfig.new && mv www/mpc-gateway.mobileconfig.new www/mpc-gateway.mobileconfig
    write_certificate_page "$caname" > www/certificate.html.new && mv www/certificate.html.new www/certificate.html
}
uuid() { echo "$1" | sed 's/^\(........\)\(....\)\(....\)\(....\)\(............\).*/\1-\2-\3-\4-\5/'; }
# An iPhone or iPad configuration profile holding the root. Its ids come from the certificate: installing it again
# replaces it, and another device's sits beside it.
write_profile() {   # the authority's name
    h=$(sha256sum < www/root.crt | cut -d' ' -f1)
    a=$(uuid "$h"); b=$(uuid "${h#????????????????????????????????}")
    cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
<key>PayloadContent</key>
<array>
<dict>
<key>PayloadCertificateFileName</key><string>root.crt</string>
<key>PayloadContent</key>
<data>
$(sed '/-----/d' www/root.crt)
</data>
<key>PayloadDisplayName</key><string>$1</string>
<key>PayloadIdentifier</key><string>mpc-gateway.$a.root</string>
<key>PayloadType</key><string>com.apple.security.root</string>
<key>PayloadUUID</key><string>$b</string>
<key>PayloadVersion</key><integer>1</integer>
</dict>
</array>
<key>PayloadDescription</key><string>Lets this device trust the web pages of your MPC.</string>
<key>PayloadDisplayName</key><string>$1</string>
<key>PayloadIdentifier</key><string>mpc-gateway.$a</string>
<key>PayloadType</key><string>Configuration</string>
<key>PayloadUUID</key><string>$a</string>
<key>PayloadVersion</key><integer>1</integer>
</dict>
</plist>
EOF
}
# How to install it on each system. The commands hold the certificate itself, so there's nothing to download first.
write_certificate_page() {   # the authority's name
    cat <<'EOF'
<!doctype html>
<html lang="en">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>MPC Gateway certificate</title>
EOF
    style
    cat <<EOF
<main>
<header><h1>Certificate</h1><a class="nav" href="/">Start page</a></header>
<p class="sub">Install this MPC's certificate authority once on each phone or computer, and its browsers stop warning
about the gateway. Do it on a network you trust. Its name there: <b>$1</b></p>
EOF
    if [ $LIMITED = 1 ]; then
        echo '<p class="sub">It only works for local names (.local) and private network addresses, not for other websites.</p>'
    else
        echo '<p class="warn">This certificate authority could sign for any website, and its key is on the MPC. Make a new one, limited to local addresses, at the bottom of this page before you install it.</p>'
    fi
    cat <<EOF
<details id="ios"><summary>iPhone and iPad</summary><ol>
<li>In Safari, open the <a href="/mpc-gateway.mobileconfig">profile</a> and allow the download.</li>
<li>In the Settings app, tap <b>Profile Downloaded</b> (or General, VPN &amp; Device Management), then <b>Install</b>. It says
"Not Verified": that's expected.</li>
<li>Go to General, About, <b>Certificate Trust Settings</b> and turn on <b>$1</b>. Without this step nothing changes.</li>
</ol></details>
<details id="mac"><summary>Mac</summary>
<p>Paste this into Terminal and confirm with your password. Then restart the browser.</p>
<pre>cat &gt; /tmp/mpc-gateway.crt &lt;&lt;'END'
$(cat www/root.crt)
END
security add-trusted-cert -r trustRoot -p ssl -k ~/Library/Keychains/login.keychain-db /tmp/mpc-gateway.crt</pre>
<button type="button" class="copy">Copy</button></details>
<details id="windows"><summary>Windows</summary>
<p>Paste this into PowerShell (no administrator needed), press Enter, and answer Yes. Then restart the browser.</p>
<pre>\$f = "\$env:TEMP\mpc-gateway.crt"
@'
$(cat www/root.crt)
'@ | Set-Content -Encoding ascii \$f
Import-Certificate -FilePath \$f -CertStoreLocation Cert:\CurrentUser\Root</pre>
<button type="button" class="copy">Copy</button></details>
<details id="android"><summary>Android</summary><ol>
<li>Download the <a href="/root.crt" download="mpc-gateway.crt">certificate</a>. If Android says it must be installed in
Settings, tap Close.</li>
<li>In the Settings app, go to Security &amp; privacy, More security &amp; privacy, <b>Encryption &amp; credentials</b>,
Install a certificate, <b>CA certificate</b>. (Names differ between phones: searching Settings for "CA certificate" helps.)</li>
<li>Tap <b>Install anyway</b> and pick mpc-gateway.crt.</li>
</ol><p>Android has no one-tap install for this. Chrome uses the certificate; many other apps don't.</p></details>
<details id="linux"><summary>Linux</summary>
<p>Download the <a href="/root.crt" download="mpc-gateway.crt">certificate</a>, then, in the folder it's in:</p>
<p>Arch, Fedora:</p><pre>sudo trust anchor mpc-gateway.crt</pre>
<p>Debian, Ubuntu:</p><pre>sudo cp mpc-gateway.crt /usr/local/share/ca-certificates/ &amp;&amp; sudo update-ca-certificates</pre>
<p>A browser that still warns needs it in its own certificate settings, under Authorities.</p></details>
<details id="new"><summary>Make a new certificate authority</summary>
<p>For an MPC that changed hands, or whose files someone else may have copied. Every phone and computer needs the new one
installed, and you should remove the old one, <b>$1</b>, from each.</p>
<button type="button" id="renew">Make a new one</button><p id="msg" role="status"></p></details>
</main>
EOF
    cat <<'EOF'
<script>
const ua = navigator.userAgent;
const os = /iPhone|iPad/.test(ua) || (/Macintosh/.test(ua) && navigator.maxTouchPoints > 1) ? "ios" : /Android/.test(ua) ? "android" :
  /Macintosh/.test(ua) ? "mac" : /Windows/.test(ua) ? "windows" : "linux";
document.getElementById(os).open = true;
for (const b of document.querySelectorAll(".copy")) b.addEventListener("click", async () => {
  const pre = b.previousElementSibling;
  try { await navigator.clipboard.writeText(pre.textContent + "\n"); b.textContent = "Copied"; }
  catch (e) { getSelection().selectAllChildren(pre); b.textContent = "Selected: copy it"; }
});
const renew = document.getElementById("renew"), msg = document.getElementById("msg");
let sure = false;
renew.addEventListener("click", async () => {
  if (!sure) { sure = true; renew.textContent = "Yes, replace it"; return; }
  renew.disabled = true;
  try {
    const r = await fetch(location.origin + "/settings/api", {method: "POST", body: "new_ca=1",
      headers: {"X-Gateway-Settings": "1", "Content-Type": "application/x-www-form-urlencoded"}}), d = await r.json();
    if (!r.ok) throw new Error(d.error || r.status);
    msg.className = "ok"; msg.textContent = "The gateway is starting again with a new one. This page reloads; the browser will warn until you install it.";
    setTimeout(() => location.reload(), 10000);
  } catch (e) { msg.className = "err"; msg.textContent = "Not done: " + e.message; renew.disabled = false; }
});
</script>
</html>
EOF
}

# The pages' look (dark, neon accents).
style() {
    cat <<'EOF'
<style>
:root{--bg:#120d1f;--card:#1d1530;--fg:#f1eafc;--dim:#a99bc4;--accent:#ff4fd8;--up:#3ee6a4;--down:#ff6b6b;--warn:#ffb84f}
*{box-sizing:border-box}body{margin:0;font:16px/1.4 system-ui,sans-serif;background:var(--bg);color:var(--fg)}
main{max-width:44rem;margin:0 auto;padding:1.5rem 1rem}h1{font-size:1.4rem;margin:0 0 .2rem;flex:1}
header{display:flex;align-items:baseline;gap:1rem}a.nav{color:var(--accent);text-decoration:none;font-weight:600}
p.sub{color:var(--dim);margin:0 0 1.2rem}ul{list-style:none;padding:0;margin:0}
li{display:flex;align-items:center;gap:.8rem;background:var(--card);border-radius:.6rem;padding:.8rem 1rem;margin:.5rem 0}
li a.name{color:var(--fg);font-weight:600;text-decoration:none;flex:1}li a.name:hover{color:var(--accent)}
li.down a.name{color:var(--dim);pointer-events:none}small{color:var(--dim)}
.dot{width:.7rem;height:.7rem;border-radius:50%;background:var(--down);flex:none}li.up .dot{background:var(--up)}
.empty{color:var(--dim)}footer{margin-top:2rem;color:var(--dim);font-size:.9rem}footer a,.warn a{color:var(--accent)}
.warn{border:1px solid var(--warn);color:var(--warn);border-radius:.6rem;padding:.7rem 1rem;margin:0 0 1rem}
form{display:grid;gap:.9rem}label{display:grid;gap:.25rem;font-weight:600}label small{font-weight:400}
input,select{font:inherit;color:var(--fg);background:var(--card);border:1px solid #3a2d57;border-radius:.4rem;padding:.5rem .6rem;width:100%}
input:focus,select:focus{outline:2px solid var(--accent);border-color:transparent}
label.check{display:flex;align-items:center;gap:.6rem}label.check input{width:auto}
fieldset{border:1px solid #3a2d57;border-radius:.6rem;padding:.8rem 1rem;display:grid;gap:.9rem}legend{color:var(--dim);padding:0 .4rem}
button{font:inherit;font-weight:700;color:#120d1f;background:var(--accent);border:0;border-radius:.5rem;padding:.7rem 1.2rem;cursor:pointer;justify-self:start}
button:disabled{opacity:.5;cursor:default}#msg{min-height:1.4em}#msg.err{color:var(--down)}#msg.ok{color:var(--up)}
details{background:var(--card);border-radius:.6rem;padding:.8rem 1rem;margin:.5rem 0}summary{font-weight:600;cursor:pointer}
details a,p.sub a{color:var(--accent)}details li{display:list-item;background:none;padding:0;margin:.5rem 0}details ol{padding-left:1.3rem}
ol{list-style:decimal}pre{background:var(--bg);border-radius:.4rem;padding:.7rem;overflow-x:auto;font-size:.8rem}
</style>
EOF
}

# The settings page: a form over gateway-settings (/settings/api). Static: it reads the settings when it opens.
write_settings_page() {
    {
    cat <<'EOF'
<!doctype html>
<html lang="en">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>MPC Gateway settings</title>
EOF
    style
    cat <<'EOF'
<main>
<header><h1>Settings</h1><a class="nav" href="/">Start page</a></header>
<p class="sub">Saved to the gateway's settings file. The gateway starts again with them in a few seconds.</p>
<form id="f" autocomplete="off">
<fieldset><legend>Login</legend>
<label>User name<input name="user" required maxlength="32" pattern="[A-Za-z0-9._\-]+"></label>
<label>New password<input name="password" type="password" maxlength="128" placeholder="unchanged">
<small id="pwnote">No spaces, quotes or backslashes. Leave empty to keep the one there is.</small></label>
</fieldset>
<fieldset><legend>Network</legend>
<label>Device name<input name="hostname" maxlength="63" pattern="[a-z0-9]([a-z0-9\-]*[a-z0-9])?" autocapitalize="none" spellcheck="false">
<small>The MPC answers at this name with .local after it. Lower-case letters, digits and hyphens; empty for its stock name.
Two of the same model on one network need different names.</small></label>
<label>Listen on<select name="bind"><option value="127.0.0.1">This device only (reach it through an SSH tunnel)</option>
<option value="0.0.0.0">Every network the device is on</option></select></label>
<label>HTTPS port<input name="port" type="number" min="1" max="65535" required></label>
<label>Your own forwards<input name="forward" placeholder="name:local_port:gateway_port ..." pattern="([A-Za-z0-9_\-]+:[0-9]+:[0-9]+)?( [A-Za-z0-9_\-]+:[0-9]+:[0-9]+)*">
<small>For servers that declare nothing: each one a port of the gateway, behind the password.</small></label>
</fieldset>
<fieldset><legend>Advanced</legend>
<label class="check"><input name="enabled" type="checkbox">Run the gateway <small>(at MPC's next start)</small></label>
<label>CPU priority (nice)<input name="nice" type="number" min="0" max="19" required><small>0 to 19, higher is gentler; at MPC's next start.</small></label>
<label>Memory limit, MB<input name="memory_mb" type="number" min="16" max="4096" required></label>
<label>Look for addins and addresses every, seconds<input name="rescan_s" type="number" min="2" max="3600" required></label>
<label>Log file<input name="log" placeholder="none" pattern="(\/[A-Za-z0-9._\-]+)*"></label>
<label>Your own Caddyfile<input name="config" placeholder="none: made from these settings" pattern="(\/[A-Za-z0-9._\-]+)*">
<small>Replaces everything here but the login, the CPU priority and the memory limit, the settings page included.</small></label>
<label>Folder of the addins<input name="addins_dir" placeholder="this folder's parent" pattern="(\/[A-Za-z0-9._\-]+)*"></label>
</fieldset>
<button id="save">Save</button>
<p id="msg" role="status"></p>
</form>
</main>
<script>
EOF
    case "$STOCK" in *[!A-Za-z0-9-]*) echo 'const stock = "";' ;; *) echo "const stock = \"$STOCK\";" ;; esac
    cat <<'EOF'
document.querySelector("[name=hostname]").placeholder = stock;
// Fetched by origin: a page opened with user:password@ in its address can't fetch a relative URL.
const api = location.origin + "/settings/api", f = document.getElementById("f"), msg = document.getElementById("msg");
const keys = ["user", "hostname", "bind", "port", "forward", "nice", "memory_mb", "rescan_s", "log", "config", "addins_dir"];
const say = (t, c) => { msg.textContent = t; msg.className = c || ""; };
async function load() {
  try {
    const r = await fetch(api, {cache: "no-store"}), d = await r.json();
    if (!r.ok) throw new Error(d.error || r.status);
    for (const k of keys) f.elements[k].value = d[k] || "";
    f.elements.user.value ||= "mpc"; f.elements.bind.value ||= "127.0.0.1"; f.elements.port.value ||= "443";
    f.elements.nice.value ||= "19"; f.elements.memory_mb.value ||= "64"; f.elements.rescan_s.value ||= "10";
    f.elements.enabled.checked = d.enabled !== "0";
    if (d.default_password) document.getElementById("pwnote").textContent =
      "The password is still the default, mpc. No spaces, quotes or backslashes.";
  } catch (e) { say("Couldn't read the settings: " + e.message, "err"); }
}
f.addEventListener("submit", async ev => {
  ev.preventDefault();
  const b = new URLSearchParams();
  for (const k of keys) b.set(k, f.elements[k].value.trim());
  b.set("enabled", f.elements.enabled.checked ? "1" : "0");
  if (f.elements.password.value) b.set("password", f.elements.password.value);
  document.getElementById("save").disabled = true; say("Saving…");
  try {
    const r = await fetch(api, {method: "POST", body: b, headers: {"X-Gateway-Settings": "1"}}), d = await r.json();
    if (!r.ok) throw new Error(d.error || r.status);
    const port = b.get("port"), local = ["127.0.0.1", "localhost", "::1"].includes(location.hostname);
    if (b.get("bind") === "127.0.0.1" && !local) {
      say("Saved. The gateway now listens on the device only: reach it through an SSH tunnel to port " + port + ".", "ok");
      return;
    }
    // reached by name: go on at the new one. By address: stay there.
    const name = b.get("hostname") || stock;
    let host = location.hostname;
    if (name && host.endsWith(".local")) host = name + ".local"; else if (name && /^[a-z0-9-]+$/i.test(host)) host = name;
    const url = local ? location.origin + "/" : "https://" + host + (port === "443" ? "" : ":" + port) + "/";
    say("Saved. The gateway is starting again with the new settings; opening " + url + " …", "ok");
    setTimeout(() => { location.href = url; }, 7000);
  } catch (e) { say("Not saved: " + e.message, "err"); document.getElementById("save").disabled = false; }
});
load();
</script>
</html>
EOF
    } > www/settings.html.new && mv www/settings.html.new www/settings.html
}

# The start page, with the list as it is now; its script reads services.json again every few seconds.
write_page() {   # file with the list's rows
    h=$(hostname 2>/dev/null | tr -d '<>&"'); [ -n "$h" ] || h=MPC
    {
    cat <<'EOF'
<!doctype html>
<html lang="en">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>MPC Gateway</title>
EOF
    style
    echo "<main><header><h1>$h</h1><a class=\"nav\" href=\"/settings/\">Settings</a></header>"
    a=""
    if [ "$BIND" = 0.0.0.0 ]; then
        case "$h" in localhost|*[!A-Za-z0-9-]*) ;; *) a=https://$h.local; [ "$PORT" = 443 ] || a=$a:$PORT ;; esac
    fi
    echo "<p class=\"sub\">Web services on this device${a:+, at <a href=\"$a/\">$a</a>}</p>"
    if [ "$DEFAULT_PW" = 1 ]; then
        if [ "$BIND" = 0.0.0.0 ]; then w="anyone on your network can log in with it."; else w="change it before you open the gateway to your network."; fi
        echo "<p class=\"warn\">This gateway still has the default password, mpc: $w <a href=\"/settings/\">Change it</a></p>"
    fi
    echo '<ul id="list">'
    cat "$1"
    cat <<'EOF'
</ul>
<footer>To stop the certificate warning, <a href="/certificate/">install this device's certificate</a> on your phone or
computer.</footer>
</main>
<script>
// Port services link to this page's host name on their own port. The list refreshes from services.json (by origin:
// a page opened with user:password@ in its address can't fetch a relative one).
function ports() {
  for (const a of document.querySelectorAll("a[data-port]")) a.href = "https://" + location.hostname + ":" + a.dataset.port + "/";
}
function el(t, c, x) { const e = document.createElement(t); if (c) e.className = c; if (x) e.textContent = x; return e; }
async function load() {
  try {
    const r = await fetch(location.origin + "/services.json", {cache: "no-store"});
    if (!r.ok) return;
    const d = await r.json(), list = document.getElementById("list");
    list.replaceChildren();
    if (!d.services.length) list.append(el("li", "empty", "No addin declares a web service yet."));
    for (const s of d.services) {
      const li = el("li", s.up ? "up" : "down"), a = el("a", "name", s.name);
      if (s.path) a.href = s.path; else { a.dataset.port = s.gateway_port; a.href = "#"; }
      li.append(el("span", "dot"), a, el("small", "", (s.up ? "" : "not running · ") + (s.path || "port " + s.gateway_port)));
      list.append(li);
    }
    ports();
  } catch (e) { }
}
ports(); setInterval(load, 5000);
</script>
</html>
EOF
    } > www/index.html.new && mv www/index.html.new www/index.html
}

# Writes Caddyfile from the settings, the services and the addresses now. A route of yours that Caddy refuses is left
# out (and logged), so one broken route never stops the rest.
configure() {
    R=$(routes)
    write_caddyfile Caddyfile "$R"
    if ! valid Caddyfile; then
        for f in $R; do
            write_caddyfile Caddyfile.test "$f"
            valid Caddyfile.test || { say "route $f: Caddy refuses it, skipped"; SKIP="$SKIP$f "; }
        done
        rm -f Caddyfile.test
        R=$(routes)
        write_caddyfile Caddyfile "$R"
        valid Caddyfile || { say "Caddy refuses the config even without your routes"; return 1; }
    fi
    write_status
}

HOSTS=$(hosts)
SERVICES=$(services)
mkdir -p www
rm -f www/index.html www/certificate.html   # made again: they show this start's settings, and may come from an older version
write_settings_page
if [ -n "$USERCFG" ]; then
    CFG=$USERCFG
    [ -r "$CFG" ] || { say "config=$CFG can't be read"; exit 1; }
    write_status
else
    CFG=$D/Caddyfile
    configure || exit 1
fi

alive() { [ -r "/proc/$1/stat" ] && ! sed 's/.*) //' "/proc/$1/stat" | grep -q '^Z'; }

# A gateway left by an earlier MPC (still stopping, or started by a launcher that doesn't stop it): stop its script
# first (it stops its Caddy and would otherwise start it again while that MPC lingers), then any Caddy still left.
stop_old() {   # pid file, what the command line must hold
    [ -s "$1" ] || return 0
    old=$(cat "$1")
    case "$old" in ''|*[!0-9]*) return 0 ;; esac
    [ "$old" != $$ ] || return 0
    # ours: run from this folder (by cwd and command line; exe can name an emulator in tests)
    if alive "$old" && [ "$(readlink "/proc/$old/cwd" 2>/dev/null)" = "$D" ] &&
        tr '\0' ' ' < "/proc/$old/cmdline" 2>/dev/null | grep -q "$2"; then
        say "stopping the gateway of an earlier MPC run ($old)"
        kill "$old" 2>/dev/null
        i=0; while alive "$old" && [ $i -lt 50 ]; do sleep 0.2; i=$((i + 1)); done
        alive "$old" && kill -9 "$old" 2>/dev/null
    fi
    return 0
}
stop_old run.pid 'gateway-run\.sh'
stop_old "$PIDFILE" '\./caddy run '
stop_old settings.pid '\./gateway-settings '
echo $$ > run.pid
rm -f settings.changed

CADDY=""
start() {
    ./caddy run --config "$CFG" --adapter caddyfile < /dev/null >> "$LOG" 2>&1 &
    CADDY=$!
    echo "$CADDY" > "$PIDFILE"
    STARTED=$(date +%s)
    say "started Caddy $CADDY on $BIND:$PORT for: $(echo $HOSTS); services: $(printf '%s\n' "$SERVICES" | cut -f1 | tr '\n' ' ')"
}
# The settings page's backend: on a socket here, only Caddy (behind the password) talks to it. It writes the settings
# file and settings.changed, and the loop below starts everything again with the new settings.
HELPER=""
start_helper() {
    ./gateway-settings "$D/settings.sock" "$D/$CONF" < /dev/null >> "$LOG" 2>&1 &
    HELPER=$!
    echo "$HELPER" > settings.pid
}
halt() {   # Caddy and the settings backend
    if [ -n "$CADDY" ] && alive "$CADDY"; then
        kill "$CADDY" 2>/dev/null
        i=0; while alive "$CADDY" && [ $i -lt 25 ]; do sleep 0.2; i=$((i + 1)); done
        alive "$CADDY" && kill -9 "$CADDY" 2>/dev/null
        wait "$CADDY" 2>/dev/null
    fi
    if [ -n "$HELPER" ]; then kill "$HELPER" 2>/dev/null; wait "$HELPER" 2>/dev/null; fi
    rm -f "$PIDFILE" settings.pid settings.sock
}
stop() {
    # Ignored, not back to their defaults: systemd sends TERM to every process of the service, and again to those left
    # once MPC has exited. The second one would end this script before halt gets to its kill -9.
    trap '' TERM INT HUP
    halt
    [ "$(cat run.pid 2>/dev/null)" = $$ ] && rm -f run.pid
    say "stopped"
    exit 0
}
trap stop TERM INT HUP

say "MPC $MPC started"
DELAY=5
start_helper
start
LAST=$(date +%s)
while kill -0 "$MPC" 2>/dev/null; do
    if [ -e settings.changed ]; then
        rm -f settings.changed
        say "settings changed on the settings page: starting again with them"
        halt
        trap - TERM INT HUP
        exec sh "$D/gateway-run.sh"
    fi
    alive "$HELPER" || { wait "$HELPER" 2>/dev/null; say "the settings backend exited; starting it again"; start_helper; }
    if ! alive "$CADDY"; then
        wait "$CADDY" 2>/dev/null; rc=$?
        ran=$(( $(date +%s) - STARTED ))
        [ $ran -ge 60 ] && DELAY=5
        say "Caddy exited ($rc) after ${ran}s; starting it again in ${DELAY}s"
        sleep "$DELAY"
        DELAY=$((DELAY * 2)); [ $DELAY -le 300 ] || DELAY=300
        kill -0 "$MPC" 2>/dev/null || break
        start
    fi
    now=$(date +%s)
    if [ $((now - LAST)) -ge "$RESCAN" ]; then
        LAST=$now
        if [ -n "$USERCFG" ]; then write_status
        else
            nh=$(hosts); ns=$(services)
            if [ "$nh" != "$HOSTS" ] || [ "$ns" != "$SERVICES" ]; then
                [ "$nh" != "$HOSTS" ] && say "addresses changed: $(echo $nh)"
                [ "$ns" != "$SERVICES" ] && say "services changed: $(printf '%s\n' "$ns" | cut -f1 | tr '\n' ' ')"
                HOSTS=$nh; SERVICES=$ns
                if configure && ./caddy reload --config "$CFG" --adapter caddyfile --address "unix/$D/admin.sock" >> "$LOG" 2>&1; then
                    say "Caddy reloaded"
                else
                    say "reload failed: starting Caddy again"
                    kill "$CADDY" 2>/dev/null
                fi
            else
                write_status
            fi
        fi
    fi
    sleep 2
done
say "MPC $MPC has exited"
stop
