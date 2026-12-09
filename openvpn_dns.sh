#!/usr/bin/env bash
# openvpn_dns.sh — OpenVPN para MikroTik (RouterOS v6 y v7), sin NAT.
#
# Un OpenVPN por MikroTik: el MikroTik N conecta al puerto PUERTO_BASE+N/tcp y usa el
# túnel RED_BASE.N.0/24 (el VPS es .1 y el MikroTik .2). Lo que los abonados mandan a
# RED_BASE.N.1 llega al VPS con la IP real del abonado.
#
# Las redes de los abonados pueden repetirse entre MikroTik: cada túnel tiene su propia
# tabla de ruteo, y lo que el VPS responde desde RED_BASE.N.1 vuelve por el túnel N,
# sea cual sea la IP del abonado.
#
# Requisitos: Debian 11+ o Ubuntu 22.04+ (OpenVPN 2.5 o superior), root y /dev/net/tun.
# Uso: bash openvpn_dns.sh              menú
#      bash openvpn_dns.sh instalar     instala y agrega el primer MikroTik
#      bash openvpn_dns.sh agregar      agrega un MikroTik
#      bash openvpn_dns.sh restringir-tuneles 53   (opcional) por los túneles solo esos puertos
#      bash openvpn_dns.sh abrir-tuneles           quita esa restricción

set -Eeuo pipefail
umask 077

###################### CONFIGURACIÓN ######################
PUERTO_BASE=1194        # el MikroTik N escucha en PUERTO_BASE+N/tcp (1195..1204)
MAX_MIKROTIK=10         # puertos abiertos en el proveedor: 1195 a 1204
RED_BASE="100.64"       # el MikroTik N usa RED_BASE.N.0/24
TABLA_BASE=1000         # tabla de ruteo del túnel N = TABLA_BASE+N
MIKROTIK_INTERFAZ="open-vpn"
# Compatibilidad RouterOS v6: AES-256-CBC y SHA1, sin tls-crypt ni tls-auth
# (el ovpn-client de MikroTik no los soporta).
CIPHER="AES-256-CBC"
AUTH="SHA1"
###########################################################

DIR_SERVER="/etc/openvpn/server"   # openvpn-server@mtN lee mtN.conf de aquí
DIR_MT="/etc/openvpn/mt"           # PKI, usuarios, CCD y scripts de este instalador
USUARIOS="${DIR_MT}/usuarios"      # usuario:N:hash SHA-512 (ninguna clave en texto plano)
SCRIPT_UP="${DIR_MT}/tunel-up.sh"
SCRIPT_AUTH="${DIR_MT}/verificar-usuario.sh"
DIR_BACKUP="/root/backups"

trap 'echo "ERROR: falló el script en la línea $LINENO. Revise el mensaje anterior." >&2' ERR

log()  { echo -e "\033[1;32m[OK]\033[0m $*"; }
warn() { echo -e "\033[1;33m[AVISO]\033[0m $*" >&2; }
die()  { echo -e "\033[1;31m[ERROR]\033[0m $*" >&2; exit 1; }

need_root() {
  [[ "${EUID}" -eq 0 ]] || die "Este script debe ejecutarse como root. Use: sudo bash $0"
}

check_os() {
  local version
  # shellcheck disable=SC1091
  . /etc/os-release 2>/dev/null || die "No se pudo leer /etc/os-release."
  version="${VERSION_ID:-0}"
  version="${version%%.*}"
  case "${ID:-}" in
    debian) [[ "$version" -ge 11 ]] || die "Requiere Debian 11 o superior." ;;
    ubuntu) [[ "$version" -ge 22 ]] || die "Requiere Ubuntu 22.04 o superior (OpenVPN 2.5+)." ;;
    *) die "Distribución no soportada: ${ID:-desconocida}. Use Debian 11+ o Ubuntu 22.04+." ;;
  esac
}

check_tun() {
  [[ -e /dev/net/tun ]] || die "TUN no está disponible. Habilite /dev/net/tun en el VPS/contenedor."
  (exec 7<>/dev/net/tun) 2>/dev/null || die "TUN existe pero no se puede abrir. Revise permisos del VPS/contenedor."
}

respaldar() {
  local destino r rutas=()
  for r in etc/openvpn etc/ufw etc/systemd/networkd.conf.d; do
    if [[ -e "/$r" ]]; then rutas+=("$r"); fi
  done
  if [[ ${#rutas[@]} -eq 0 ]]; then return 0; fi
  install -d -m 0700 "$DIR_BACKUP"
  destino="${DIR_BACKUP}/openvpn-mt-$(date +%Y%m%d-%H%M%S).tar.gz"
  tar -C / -czf "$destino" "${rutas[@]}"
  log "Respaldo: ${destino}"
}

ip_publica() {
  local ip url
  for url in https://api.ipify.org https://ifconfig.me/ip; do
    ip="$(curl -4fsS --max-time 8 "$url" 2>/dev/null || true)"
    if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      echo "$ip"
      return 0
    fi
  done
  echo "CAMBIE_POR_IP_PUBLICA_DEL_VPS"
}

# Con UFW instalado la regla se agrega aunque esté apagado: queda guardada y vale en cuanto
# alguien lo active (p. ej. un instalador que se corre después). Sin UFW no se toca nada.
ufw_instalado() {
  command -v ufw >/dev/null 2>&1
}

################ OPCIONAL: restringir lo que entra por los túneles ################
# Cada túnel acepta cualquier IP de origen (iroute 0/1 + 128/1). Si el VPS permite SSH u otro
# servicio por IP de origen (sin mirar la interfaz), un origen falsificado por un túnel llegaría
# a RED_BASE.N.1. Esta opción deja entrar por tun+ solo los puertos indicados (más las
# respuestas de conexiones ya abiertas) y descarta el resto, antes de las reglas de usuario de
# UFW. No se aplica sola: cada VPS sirve algo distinto por el túnel.
UFW_BEFORE="/etc/ufw/before.rules"
MARCA_INI="# BEGIN openvpn-mikrotik: puertos permitidos por los tuneles"
MARCA_FIN="# END openvpn-mikrotik"

quitar_bloque_tuneles() {
  local tmp
  tmp="$(mktemp)"
  awk -v ini="$MARCA_INI" -v fin="$MARCA_FIN" '
    $0 == ini { dentro = 1; next }
    dentro && $0 == fin { dentro = 0; next }
    !dentro { print }' "$UFW_BEFORE" > "$tmp"
  cat "$tmp" > "$UFW_BEFORE"
  rm -f "$tmp"
}

aplicar_ufw() {
  if LC_ALL=C ufw status 2>/dev/null | grep -q '^Status: active'; then
    ufw reload >/dev/null
    log "UFW recargado."
  else
    log "UFW está apagado: las reglas quedan guardadas y valen en cuanto se active."
  fi
}

restringir_tuneles() {
  local entrada="${1:-}" p puertos=() tmp bloque
  ufw_instalado || die "Esta opción usa UFW y no está instalado."
  [[ -f "$UFW_BEFORE" ]] || die "No existe ${UFW_BEFORE}."
  if [[ -z "$entrada" ]]; then
    set +e
    entrada=$(dialog --clear --backtitle "OpenVPN MikroTik" \
      --title "Restringir lo que entra por los túneles" \
      --inputbox "Puertos que el VPS atiende por los túneles (TCP y UDP), separados por espacio o coma.\nTodo lo demás que entre por tun+ se descarta (SSH, paneles, exporters...).\nEjemplo DNS: 53" \
      11 76 "53" 2>&1 >/dev/tty)
    local rc=$?
    set -e
    clear || true
    [[ "$rc" -eq 0 ]] || return 0
  fi
  for p in ${entrada//,/ }; do
    [[ "$p" =~ ^[0-9]+$ ]] && (( p >= 1 && p <= 65535 )) || die "Puerto no válido: ${p}"
    puertos+=("$p")
  done
  [[ ${#puertos[@]} -gt 0 ]] || die "Indique al menos un puerto (p. ej. 53)."
  grep -q '^# ufw-not-local$' "$UFW_BEFORE" || die "No encuentro '# ufw-not-local' en ${UFW_BEFORE}: revíselo a mano."

  respaldar
  quitar_bloque_tuneles
  bloque="$(mktemp)"
  {
    echo "$MARCA_INI"
    echo "# Generado por openvpn_dns.sh el $(date '+%F %T'). Quitar con: bash openvpn_dns.sh abrir-tuneles"
    for p in "${puertos[@]}"; do
      echo "-A ufw-before-input -i tun+ -p udp --dport ${p} -j ACCEPT"
      echo "-A ufw-before-input -i tun+ -p tcp --dport ${p} -j ACCEPT"
    done
    echo "-A ufw-before-input -i tun+ -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT"
    echo "-A ufw-before-input -i tun+ -j DROP"
    echo "$MARCA_FIN"
  } > "$bloque"
  tmp="$(mktemp)"
  awk -v f="$bloque" '
    $0 == "# ufw-not-local" && !h { while ((getline l < f) > 0) print l; h = 1 }
    { print }' "$UFW_BEFORE" > "$tmp"
  cat "$tmp" > "$UFW_BEFORE"
  rm -f "$tmp" "$bloque"
  aplicar_ufw
  log "Por los túneles solo entran los puertos: ${puertos[*]} (TCP y UDP)."
}

abrir_tuneles() {
  ufw_instalado || die "UFW no está instalado: no hay restricción que quitar."
  if ! grep -qxF "$MARCA_INI" "$UFW_BEFORE"; then
    log "No hay restricción de túneles puesta por este script."
    return 0
  fi
  respaldar
  quitar_bloque_tuneles
  aplicar_ufw
  log "Restricción quitada: por los túneles vuelven a valer las reglas normales de UFW."
}

crear_pki() {
  local era="${DIR_MT}/easy-rsa"
  if [[ -s "${DIR_MT}/server.crt" ]]; then
    log "La PKI ya existe: se reutiliza."
    return 0
  fi
  rm -rf "$era"
  install -d -m 0700 "$era"
  cp -a /usr/share/easy-rsa/. "$era/"
  (
    cd "$era"
    ./easyrsa --batch init-pki
    EASYRSA_CA_EXPIRE=3650 ./easyrsa --batch --req-cn="cn_$(openssl rand -hex 8)" build-ca nopass
    EASYRSA_CERT_EXPIRE=3650 ./easyrsa --batch build-server-full server nopass
  )
  openssl dhparam -out "${DIR_MT}/dh.pem" 2048
  chmod 0644 "${DIR_MT}/dh.pem"
  install -m 0644 "${era}/pki/ca.crt" "${DIR_MT}/ca.crt"
  install -m 0644 "${era}/pki/issued/server.crt" "${DIR_MT}/server.crt"
  install -m 0600 "${era}/pki/private/server.key" "${DIR_MT}/server.key"
}

escribir_scripts() {
  cat > "$SCRIPT_UP" <<EOF
#!/bin/sh
# 'up' de cada túnel (openvpn_dns.sh). Lo que el VPS responde desde la IP de este túnel
# (\$ifconfig_local = ${RED_BASE}.N.1) sale por este túnel: la respuesta a un abonado
# vuelve al MikroTik que preguntó aunque otro MikroTik tenga la misma red.
set -e
PATH=/usr/sbin:/usr/bin:/sbin:/bin
n=\$(echo "\$ifconfig_local" | cut -d. -f3)
tabla=\$(( ${TABLA_BASE} + n ))
ip route replace default dev "\$dev" table "\$tabla"
while ip rule del from "\$ifconfig_local" lookup "\$tabla" 2>/dev/null; do :; done
ip rule add from "\$ifconfig_local" lookup "\$tabla" priority "\$tabla"
EOF

  cat > "$SCRIPT_AUTH" <<EOF
#!/bin/sh
# auth-user-pass-verify via-file (openvpn_dns.sh).
# \$1 = número de MikroTik de la instancia, \$2 = archivo con usuario y clave.
# Cada usuario vale solo en su instancia; la clave se compara con su hash SHA-512.
PATH=/usr/sbin:/usr/bin:/sbin:/bin
n="\$1"
usuario=\$(sed -n 1p "\$2")
clave=\$(sed -n 2p "\$2")
hash=\$(awk -F: -v u="\$usuario" -v n="\$n" '\$1 == u && \$2 == n { print \$3; exit }' "${USUARIOS}")
[ -n "\$hash" ] || exit 1
sal=\$(printf '%s' "\$hash" | cut -d'\$' -f3)
[ "\$(printf '%s\n' "\$clave" | openssl passwd -6 -salt "\$sal" -stdin)" = "\$hash" ]
EOF
  chmod 0700 "$SCRIPT_UP" "$SCRIPT_AUTH"
}

# Las reglas "from RED_BASE.N.1 lookup TABLA_BASE+N" las crea tunel-up.sh al subir cada túnel.
# systemd-networkd, con ManageForeignRoutingPolicyRules=yes (valor de fábrica), borra al reiniciarse
# las reglas que no son suyas, y unattended-upgrades lo reinicia al actualizar libc6/systemd: los
# túneles siguen arriba, nadie repone las reglas y las respuestas a los abonados salen por la
# interfaz pública. El drop-in se lo impide; además se reponen ahora las reglas que falten.
NETWORKD_DROPIN="/etc/systemd/networkd.conf.d/50-openvpn-mikrotik-reglas.conf"

proteger_reglas() {
  local n tabla
  if [[ -e /lib/systemd/system/systemd-networkd.service || -e /usr/lib/systemd/system/systemd-networkd.service ]]; then
    install -d -m 0755 "$(dirname "$NETWORKD_DROPIN")"
    printf '%s\n' \
      "# openvpn_dns.sh: que systemd-networkd no borre al reiniciarse las reglas y rutas de los túneles" \
      "# (las crea ${SCRIPT_UP}). Vale desde el próximo reinicio de systemd-networkd." \
      "[Network]" \
      "ManageForeignRoutingPolicyRules=no" \
      "ManageForeignRoutes=no" > "$NETWORKD_DROPIN"
    chmod 0644 "$NETWORKD_DROPIN"
    log "systemd-networkd ya no borrará las reglas de los túneles (${NETWORKD_DROPIN})."
  fi
  for (( n = 1; n <= MAX_MIKROTIK; n++ )); do
    ip -4 addr show dev "tun${n}" 2>/dev/null | grep -q "inet ${RED_BASE}.${n}.1/" || continue
    tabla=$(( TABLA_BASE + n ))
    ip route replace default dev "tun${n}" table "$tabla"
    if ! ip rule show | grep -q "from ${RED_BASE}.${n}.1 lookup ${tabla}\b"; then
      ip rule add from "${RED_BASE}.${n}.1" lookup "$tabla" priority "$tabla"
      warn "tun${n}: faltaba la regla from ${RED_BASE}.${n}.1 lookup ${tabla}; repuesta."
    fi
  done
}

instalar() {
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y openvpn easy-rsa openssl ca-certificates curl iproute2 dialog
  check_tun
  respaldar
  install -d -m 0755 "$DIR_SERVER"
  install -d -m 0700 "$DIR_MT"
  crear_pki
  escribir_scripts
  proteger_reglas
  touch "$USUARIOS"
  chmod 0600 "$USUARIOS"

  if systemd-detect-virt -cq 2>/dev/null; then
    # En un contenedor root no está exento de LimitNPROC=10 y la verificación de usuario forkea.
    install -d -m 0755 /etc/systemd/system/openvpn-server@.service.d
    printf '[Service]\nLimitNPROC=infinity\n' > /etc/systemd/system/openvpn-server@.service.d/limitnproc.conf
    chmod 0644 /etc/systemd/system/openvpn-server@.service.d/limitnproc.conf
    systemctl daemon-reload
  fi

  ip_publica > "${DIR_MT}/ip_publica"
  if compgen -G "${DIR_SERVER}/mt*.conf" >/dev/null; then
    log "Base de OpenVPN revisada. Ya hay MikroTik dados de alta: para otro, use «Agregar MikroTik»."
    return 0
  fi
  log "OpenVPN instalado (RouterOS v6/v7). Se agrega el primer MikroTik."
  agregar_mikrotik
}

mostrar_datos() {
  local n="$1" usuario="$2" clave="$3" puerto="$4" ip_vps="$5" ip_pub="$6"
  clear || true
  echo "###########################################################"
  echo -e "         \033[0;31mMIKROTIK ${n}\033[0m (guarde estos datos)"
  echo "###########################################################"
  echo -e "\033[0;31m        USUARIO: \e[38;5;198m${usuario}\033[0m"
  echo -e "\033[0;31m     CONTRASEÑA: \e[38;5;198m${clave}\033[0m"
  echo -e "\033[0;31m         PUERTO: \e[38;5;198m${puerto}/tcp\033[0m"
  echo -e "\033[0;31m IP VPS (túnel): \e[38;5;198m${ip_vps}\033[0m"
  echo "La contraseña no se guarda en el VPS (solo su hash): cópiela ahora."
  echo ""
  echo "########## RouterOS v7 ##########"
  cat <<EOF
/interface ovpn-client
add name=${MIKROTIK_INTERFAZ} connect-to=${ip_pub} port=${puerto} mode=ip user=${usuario} password=${clave} cipher=aes256-cbc add-default-route=no disabled=no
EOF
  echo ""
  echo "########## RouterOS v6 ##########"
  cat <<EOF
/interface ovpn-client
add name=${MIKROTIK_INTERFAZ} connect-to=${ip_pub} port=${puerto} mode=ip user=${usuario} password=${clave} cipher=aes256 add-default-route=no disabled=no
EOF
  echo ""
  echo "########## v6 y v7: tráfico hacia el VPS por el túnel, sin NAT ##########"
  cat <<EOF
/ip firewall nat
{:local p [find dynamic=no]; :if ([:len \$p] > 0) do={add chain=srcnat action=accept dst-address=${ip_vps} comment="VPS por OpenVPN sin NAT" place-before=[:pick \$p 0]} else={add chain=srcnat action=accept dst-address=${ip_vps} comment="VPS por OpenVPN sin NAT"}}
/ip firewall filter
{:local p [find dynamic=no]; :if ([:len \$p] > 0) do={add chain=forward action=accept dst-address=${ip_vps} out-interface=${MIKROTIK_INTERFAZ} comment="VPS por OpenVPN" place-before=[:pick \$p 0]} else={add chain=forward action=accept dst-address=${ip_vps} out-interface=${MIKROTIK_INTERFAZ} comment="VPS por OpenVPN"}}
EOF
  echo ""
  echo "########## Si el túnel cae: descartar en vez de salir por la WAN ##########"
  echo "# Con el túnel arriba manda su ruta (distancia 0). Caído, esta evita que el tráfico al VPS"
  echo "# salga a internet con la IP privada del abonado (la regla NAT de arriba no lo enmascara)."
  echo "# RouterOS v7:"
  echo "/ip route add dst-address=${ip_vps%.*}.0/24 blackhole=yes distance=250 comment=\"VPS por OpenVPN: no salir por WAN si el tunel cae\""
  echo "# RouterOS v6:"
  echo "/ip route add dst-address=${ip_vps%.*}.0/24 type=blackhole distance=250 comment=\"VPS por OpenVPN: no salir por WAN si el tunel cae\""
  echo ""
}

puerto_ocupado() {
  ss -Hltn "sport = :$1" 2>/dev/null | grep -q .
}

# Quita todo lo que dejó un alta fallida, para que el número N quede libre otra vez.
deshacer_mikrotik() {
  local n="$1" puerto="$2"
  systemctl disable --now "openvpn-server@mt${n}.service" >/dev/null 2>&1 || true
  rm -f "${DIR_SERVER}/mt${n}.conf"
  rm -rf "${DIR_MT}/ccd-${n}"
  sed -i "/^[^:]*:${n}:/d" "$USUARIOS"
  if ufw_instalado; then
    ufw delete allow "${puerto}/tcp" >/dev/null 2>&1 || true
  fi
}

agregar_mikrotik() {
  local n="" i usuario clave puerto ip_vps ip_pub
  [[ -s "${DIR_MT}/server.crt" ]] || die "OpenVPN no está instalado. Ejecute primero la opción 1."
  for ((i = 1; i <= MAX_MIKROTIK; i++)); do
    if [[ -e "${DIR_SERVER}/mt${i}.conf" ]]; then continue; fi
    if puerto_ocupado "$((PUERTO_BASE + i))"; then
      warn "El puerto $((PUERTO_BASE + i))/tcp ya lo usa otro servicio: se salta el MikroTik ${i}."
      continue
    fi
    n="$i"
    break
  done
  [[ -n "$n" ]] || die "No queda ningún número libre entre 1 y ${MAX_MIKROTIK} (MAX_MIKROTIK) con su puerto disponible."
  respaldar

  puerto=$((PUERTO_BASE + n))
  ip_vps="${RED_BASE}.${n}.1"
  usuario="vpn$(openssl rand -hex 6)"
  clave="$(openssl rand -hex 16)"

  # Si el número N se usó antes, sus credenciales viejas dejan de valer.
  sed -i "/^[^:]*:${n}:/d" "$USUARIOS"
  echo "${usuario}:${n}:$(printf '%s\n' "$clave" | openssl passwd -6 -stdin)" >> "$USUARIOS"

  rm -rf "${DIR_MT}/ccd-${n}"
  install -d -m 0700 "${DIR_MT}/ccd-${n}"
  cat > "${DIR_MT}/ccd-${n}/${usuario}" <<EOF
ifconfig-push ${RED_BASE}.${n}.2 255.255.255.0
# Esta instancia tiene un solo cliente: todo lo que llega por el túnel es de este
# MikroTik, sea cual sea la red de sus abonados (repetida o no con otros MikroTik).
iroute 0.0.0.0 128.0.0.0
iroute 128.0.0.0 128.0.0.0
EOF

  cat > "${DIR_SERVER}/mt${n}.conf" <<EOF
# MikroTik ${n} (usuario ${usuario}), generado por openvpn_dns.sh el $(date '+%F %T')
port ${puerto}
proto tcp4
dev tun${n}
dev-type tun
ca ${DIR_MT}/ca.crt
cert ${DIR_MT}/server.crt
key ${DIR_MT}/server.key
dh ${DIR_MT}/dh.pem
auth ${AUTH}
cipher ${CIPHER}
data-ciphers ${CIPHER}
data-ciphers-fallback ${CIPHER}
tls-version-min 1.2
verify-client-cert none
username-as-common-name
script-security 2
auth-user-pass-verify "${SCRIPT_AUTH} ${n}" via-file
up ${SCRIPT_UP}
client-config-dir ${DIR_MT}/ccd-${n}
topology subnet
server ${RED_BASE}.${n}.0 255.255.255.0
keepalive 10 120
# OpenVPN aprende cada IP de abonado como ruta propia (aunque la CCD tenga 0/1 + 128/1);
# con el tope de fábrica (256) los abonados que pasen de ahí se quedan sin servicio por el túnel.
max-routes-per-client 65536
persist-key
persist-tun
verb 3
EOF
  chmod 0600 "${DIR_SERVER}/mt${n}.conf"

  if ufw_instalado; then
    ufw allow "${puerto}/tcp" comment "OpenVPN MikroTik ${n}" >/dev/null
    log "UFW: abierto ${puerto}/tcp."
  else
    log "UFW no está instalado: no se agrega regla (abra ${puerto}/tcp si usa otro firewall)."
  fi

  # enable --now no reinicia una unidad que ya corría: enable + restart.
  systemctl enable "openvpn-server@mt${n}.service" >/dev/null 2>&1 || true
  systemctl restart "openvpn-server@mt${n}.service" || true
  sleep 2
  if ! systemctl is-active --quiet "openvpn-server@mt${n}.service"; then
    journalctl -u "openvpn-server@mt${n}" -n 20 --no-pager >&2 || true
    deshacer_mikrotik "$n" "$puerto"
    die "La instancia mt${n} no arrancó; se deshizo el alta (el log está arriba)."
  fi

  ip_pub="$(cat "${DIR_MT}/ip_publica" 2>/dev/null || true)"
  [[ -n "$ip_pub" ]] || ip_pub="$(ip_publica)"
  mostrar_datos "$n" "$usuario" "$clave" "$puerto" "$ip_vps" "$ip_pub"
}

menu() {
  local opcion rc
  if ! command -v dialog >/dev/null 2>&1; then
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y dialog
  fi
  set +e
  opcion=$(dialog --clear \
    --backtitle "OpenVPN MikroTik" \
    --title "OpenVPN para MikroTik" \
    --cancel-label "Salir" \
    --ok-label "Aceptar" \
    --menu "Seleccione una opción" \
    14 76 4 \
    1 "Instalar OpenVPN" \
    2 "Agregar MikroTik (uno por cada ISP)" \
    3 "Opcional: por los túneles solo ciertos puertos" \
    4 "Opcional: quitar esa restricción" \
    2>&1 >/dev/tty)
  rc=$?
  set -e
  clear || true
  [[ "$rc" -eq 0 ]] || exit 0
  case "$opcion" in
    1) instalar ;;
    2) agregar_mikrotik ;;
    3) restringir_tuneles ;;
    4) abrir_tuneles ;;
  esac
}

need_root
check_os
case "${1:-}" in
  instalar) instalar ;;
  agregar) agregar_mikrotik ;;
  restringir-tuneles) shift; restringir_tuneles "$*" ;;
  abrir-tuneles) abrir_tuneles ;;
  "") menu ;;
  *) die "Uso: bash $0 [instalar|agregar|restringir-tuneles [puertos]|abrir-tuneles]" ;;
esac
