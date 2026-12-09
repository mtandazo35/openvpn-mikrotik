# openvpn-mikrotik

Instalador OpenVPN para hasta 10 MikroTik (RouterOS v6 y v7) que llegan a un VPS **sin NAT**:
lo que los abonados mandan al VPS por el túnel conserva su IP real.

> **Estado:** probado en producción con 4 MikroTik (RouterOS) sobre Debian 13 y OpenVPN 2.6, varios con la
> misma red de abonados: cada respuesta vuelve por su túnel, una clave no vale en la instancia de otro y la ruta
> blackhole evita que el tráfico al VPS salga por la WAN cuando el túnel cae.

## ⚡ Quick install (one-liner)

En un VPS Debian 11+ o Ubuntu 22.04+, como root:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/mtandazo35/openvpn-mikrotik/main/openvpn_dns.sh)
```

Abre el menú: **1** instala OpenVPN y agrega el primer MikroTik, **2** agrega otro. Al final
imprime el usuario, la clave (solo esa vez) y los comandos para pegar en el MikroTik.

Sin menú:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/mtandazo35/openvpn-mikrotik/main/openvpn_dns.sh) instalar
bash <(curl -fsSL https://raw.githubusercontent.com/mtandazo35/openvpn-mikrotik/main/openvpn_dns.sh) agregar
```

## Cómo funciona

```
abonado 192.168.1.10 ──► MikroTik N ──(túnel N, sin NAT)──► VPS 100.64.N.1
                                    ◄──────── respuesta por el mismo túnel ────────
```

- **Un OpenVPN por MikroTik.** El MikroTik N conecta a `1194+N/tcp` (1195 a 1204) y usa el
  túnel `100.64.N.0/24`: el VPS es `.1` y el MikroTik `.2`.
- **Las redes de los abonados pueden repetirse entre MikroTik.** Cada túnel tiene su tabla de
  ruteo (`ip rule from 100.64.N.1 lookup 1000+N`), así que lo que el VPS responde desde
  `100.64.N.1` vuelve por el túnel N aunque otro MikroTik tenga la misma red. Por eso cada
  instancia acepta cualquier origen (`iroute` 0/1 y 128/1): tiene un solo cliente.
- **Credenciales:** usuario y clave por MikroTik, verificados contra un hash SHA-512 en
  `/etc/openvpn/mt/usuarios`. No son cuentas del sistema (no sirven para SSH) y cada usuario
  solo vale en su propia instancia. La clave se muestra una sola vez.
- **Compatibilidad RouterOS v6:** TCP, AES-256-CBC, SHA1, sin tls-crypt ni tls-auth, sin
  certificado de cliente.

## Uso

```bash
bash openvpn_dns.sh              # menú
bash openvpn_dns.sh instalar     # instala y agrega el primer MikroTik
bash openvpn_dns.sh agregar      # agrega otro MikroTik
bash openvpn_dns.sh restringir-tuneles 53   # opcional: por los túneles solo esos puertos
bash openvpn_dns.sh abrir-tuneles           # quita esa restricción
```

Al agregar un MikroTik el script imprime los comandos para pegar en RouterOS v7 o v6:
la interfaz `ovpn-client`, la excepción de NAT y la regla de forward hacia `100.64.N.1`
(las dos al principio de su cadena), y una ruta blackhole a `100.64.N.0/24` con distancia 250.

La ruta blackhole cubre el rato en que el túnel está caído (reinicio del MikroTik, corte del
VPS o de internet). Sin ella, al desaparecer la ruta del túnel, el tráfico hacia `100.64.N.1`
seguiría la ruta por defecto y, como la excepción de NAT no lo enmascara, saldría por la WAN
con la IP privada del abonado; además conntrack podría dejar fijado ese camino un rato después
de reconectar. Con el túnel arriba gana su ruta (distancia 0) y la blackhole no actúa. La
interfaz `ovpn-client` es fija: sobrevive al reinicio con el mismo nombre y la regla de forward
vuelve a valer sola al reconectar.

### Reinicios de systemd-networkd

Las reglas `from 100.64.N.1 lookup 1000+N` las crea el script `up` cuando sube cada túnel.
systemd-networkd, con su valor de fábrica (`ManageForeignRoutingPolicyRules=yes`), borra al
reiniciarse las reglas que no son suyas, y `unattended-upgrades` lo reinicia cuando actualiza
libc6 o systemd. Los túneles siguen arriba, nadie vuelve a crear las reglas y las respuestas a
los abonados salen por la interfaz pública: los abonados se quedan sin servicio por el túnel.

`instalar` deja `/etc/systemd/networkd.conf.d/50-openvpn-mikrotik-reglas.conf` con
`ManageForeignRoutingPolicyRules=no` y `ManageForeignRoutes=no` (vale desde el próximo reinicio
de networkd) y vuelve a crear en el momento las reglas que falten. En un VPS ya instalado basta con
correr otra vez `bash openvpn_dns.sh instalar`: con MikroTik dados de alta solo revisa la base.

### Opcional: por los túneles solo ciertos puertos

Cada túnel acepta cualquier IP de origen (es lo que permite redes de abonados repetidas). Si el
VPS permite SSH, un panel o un exporter por IP de origen sin mirar la interfaz (lo normal en
UFW: `22/tcp ALLOW 10.0.0.0/24`), un origen falsificado que entre por un túnel llega a
`100.64.N.1` en esos puertos, y la respuesta vuelve por el mismo túnel.

La opción 3 del menú (o `restringir-tuneles <puertos>`) agrega en `/etc/ufw/before.rules`, antes
de las reglas de usuario, un bloque que por `tun+` acepta solo los puertos indicados (TCP y UDP)
y las respuestas de conexiones ya abiertas, y descarta el resto. Para un DNS: `53` (o `53 853`
con DoT). No se aplica sola porque cada VPS sirve algo distinto por el túnel; se puede volver a
correr para cambiar los puertos, y la opción 4 (`abrir-tuneles`) la quita. Necesita UFW; con UFW
apagado el bloque queda guardado y vale al activarlo.

Antes de cada cambio deja un respaldo de `/etc/openvpn`, `/etc/ufw` y `/etc/systemd/networkd.conf.d` en
`/root/backups/openvpn-mt-<fecha>.tar.gz`.

## Requisitos

- Debian 11+ o Ubuntu 22.04+ (OpenVPN 2.5 o superior), root, `/dev/net/tun`.
- El proveedor debe dejar pasar `1195-1204/tcp`. Si UFW está instalado (activo o no), el
  script agrega la regla del puerto de cada MikroTik: con UFW apagado queda guardada y vale en
  cuanto se active. Sin UFW no toca nada; con otro firewall, abrirlo a mano.
- El servicio del VPS que atienda a los abonados tiene que escuchar en `100.64.N.1` (o responder
  desde la dirección en la que recibió). Si escucha en `0.0.0.0` sin eso, sus respuestas UDP salen
  con la IP pública y no entran en la tabla del túnel.

## Limitaciones

- Si un ISP usa CGNAT dentro de `100.64.N.0/24` (la red de su propio túnel), choca con el
  túnel: cambiar `RED_BASE` antes de instalar.
