#!/usr/bin/env bash
# instalar-imobily.sh — instala (ou atualiza) o Imobily num Ubuntu 22.04/24.04, como root.
#
#   bash instalar-imobily.sh <versao> <senha-do-pacote> [dominio] [--convivencia] [--importar=site-antigo.com.br] [--dominio-proprio=imobiliaria.com.br]
#
# --dominio-proprio=X: liga o domínio da Mari (X e www.X) no nginx do Imobily, num arquivo só dele
#   (/etc/nginx/sites-available/imobily-dominio-X). O certificado (certbot) só é pedido quando o DNS de X já aponta pra
#   este servidor; antes disso a tela diz o que falta e nada quebra. Com o HTTPS no ar, X vira o endereço oficial:
#   www.X e o site no endereço da plataforma mandam 301 pra https://X. Rodar de novo não muda nada.
#
# Rode com terminal (ssh -t): as senhas do super admin e da Mari são digitadas na tela.
# Rodar de novo atualiza o código sem perder dados (usa scripts/atualizar.sh do projeto).
#
# MODO CONVIVÊNCIA (--convivencia, ou automático quando o servidor já roda a TechSend):
#   não troca o Node do sistema (usa um Node 22 próprio em /opt/imobily/node), não mexe em ufw/fail2ban
#   (só "ufw allow" da porta nova, se o ufw estiver ativo), não instala nem atualiza pacote existente,
#   não toca em site nenhum do nginx (só cria o dele, testa com nginx -t e dá reload), limita memória e prioridade.
#
# Este arquivo não tem segredo nenhum: a senha do pacote vem no comando.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l NEEDRESTART_SUSPEND=1

CONV=0; POS=(); IMPORTAR=""; DP=""
for a in "$@"; do case "$a" in --convivencia) CONV=1;; --importar=*) IMPORTAR="${a#--importar=}";; --dominio-proprio=*) DP="${a#--dominio-proprio=}";; *) POS+=("$a");; esac; done
VERSAO="${POS[0]:-}"; SENHA="${POS[1]:-}"; DOMINIO_ARG="${POS[2]:-}"
BASE="${IMOBILY_BASE:-https://raw.githubusercontent.com/Andread420/cosmosdo-baixar/imobily-pacotes}"
NODE_DIST="${IMOBILY_NODE_DIST:-https://nodejs.org/dist/latest-v22.x}"
EMAIL_MARI="mjcabral.imobiliaria@hotmail.com"
CASA=/opt/imobily; ORIGEM=$CASA/origem; APP=$CASA/app; DADOS=/var/lib/imobily
ESTADO=/etc/imobily-instalador.conf; ENVF=/etc/imobily.env
NGX=/etc/nginx/sites-available/imobily; NGX_LINK=/etc/nginx/sites-enabled/imobily
MUDOU=()   # tudo o que esta execução criou/alterou (mostrado no fim)

passo() { echo; echo "== $*"; }
falha() { echo "ERRO: $*" >&2; exit 1; }
anota() { local x; for x in "$@"; do [[ " ${MUDOU[*]:-} " == *" $x "* ]] || MUDOU+=("$x"); done; }

[ "$(id -u)" = 0 ] || falha "rode como root"
[[ "$VERSAO" =~ ^[0-9A-Za-z._-]+$ ]] || falha "uso: bash instalar-imobily.sh <versao> <senha> [dominio] [--convivencia]"
[[ "$SENHA" =~ ^[A-Za-z0-9]{16,}$ ]] || falha "senha do pacote inválida (só letras e números)"
if [ -n "$DOMINIO_ARG" ]; then
  [[ "$DOMINIO_ARG" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?\.[a-z]{2,}$ ]] || falha "domínio inválido: $DOMINIO_ARG"
fi
if [ -n "$IMPORTAR" ]; then
  [[ "$IMPORTAR" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?\.[a-z]{2,}$ ]] || falha "site antigo inválido em --importar: $IMPORTAR"
fi
if [ -n "$DP" ]; then
  [[ "$DP" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?\.[a-z]{2,}$ ]] || falha "domínio inválido em --dominio-proprio: $DP (só letras minúsculas, números, ponto e traço; sem http://)"
fi
TEM_TTY=0; [ -t 0 ] && [ -t 1 ] && TEM_TTY=1
# o super admin é do dono: login e senha digitados por ele na tela. Sem terminal, não segue.
[ "$TEM_TTY" = 1 ] || falha "sem terminal. Rode o comando com ssh -t (ex.: ssh -t root@IP \"bash /root/instalar-imobily.sh ...\")"

# estado das execuções anteriores (domínio, modo, portas)
E_DOMINIO=""; E_CONV=""; E_PORTA=""; E_NPORTA=""
if [ -f $ESTADO ]; then
  E_DOMINIO=$(sed -n 's/^DOMINIO=//p' $ESTADO); E_CONV=$(sed -n 's/^CONVIVENCIA=//p' $ESTADO)
  E_PORTA=$(sed -n 's/^PORTA=//p' $ESTADO); E_NPORTA=$(sed -n 's/^NGINX_PORTA=//p' $ESTADO)
fi
# detecção automática: servidor da TechSend
if [ "$CONV" = 0 ]; then
  if [ "$E_CONV" = 1 ] || [ -d /var/www/techsend ] || grep -qs techsend /root/.pm2/dump.pm2 /home/*/.pm2/dump.pm2; then CONV=1; fi
fi
[ "$CONV" = 1 ] && echo "MODO CONVIVÊNCIA: nada do que já roda neste servidor é alterado."

# ---------------------------------------------------------------- pacotes do sistema
passo "pacotes do sistema"
for t in 1 2 3; do apt-get update -qq && break; echo "apt update falhou (espelho sincronizando?), tentando de novo em 20 s"; sleep 20; done
if [ "$CONV" = 1 ]; then
  # só o que FALTA, sem atualizar nada que já existe
  QUER="curl ca-certificates git rsync openssl sudo cron iproute2"
  FALTA=""; for p in $QUER; do dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q "install ok installed" || FALTA="$FALTA $p"; done
  if [ -n "$FALTA" ]; then
    # se instalar o que falta obrigar a atualizar algum pacote que já existe, não instala nada e para
    SOBE=$(apt-get install -s --no-upgrade --no-install-recommends $FALTA 2>/dev/null | sed -n 's/^Inst \([^ ]*\) \[.*/\1/p' | tr '\n' ' ')
    [ -z "$SOBE" ] || falha "instalar$FALTA atualizaria pacotes que já existem ($SOBE). Nada foi instalado nem mudado."
    echo "instalando o que falta:$FALTA"
    apt-get install -y -qq --no-upgrade --no-install-recommends $FALTA >/dev/null
    anota "pacotes apt:$FALTA"
  else
    echo "nada a instalar"
  fi
else
  PACOTES="curl ca-certificates git rsync openssl sudo cron nginx ufw fail2ban certbot python3-certbot-nginx iproute2 xz-utils"
  if ! apt-get install -y -qq $PACOTES >/dev/null; then
    echo "(ajustando a instalação do nginx e tentando de novo)"
    # VPS sem IPv6: o site padrão do nginx escuta em [::]:80 e a instalação do nginx falha; tira essa linha e termina
    [ -e /proc/net/if_inet6 ] || sed -i '/listen \[::\]/d' /etc/nginx/sites-available/default
    dpkg --configure -a && apt-get install -y -qq $PACOTES >/dev/null || falha "apt não instalou os pacotes"
  fi
fi
V6=""; [ -e /proc/net/if_inet6 ] && V6=1
TEM_NGINX=0; command -v nginx >/dev/null && TEM_NGINX=1

# ---------------------------------------------------------------- Node 22
node22() { [ -x "$1" ] && "$1" -e 'const [a,b]=process.versions.node.split(".").map(Number);process.exit(a===22&&b>=13?0:1)'; }
baixar_node() { # baixa o Node 22 oficial (tar.gz) e confere o sha256; extrai em $1
  local destino=$1 arq T nome
  case "$(uname -m)" in x86_64) arq=x64;; aarch64) arq=arm64;; *) falha "arquitetura sem suporte: $(uname -m)";; esac
  T=$(mktemp -d)
  curl -fsSL "$NODE_DIST/SHASUMS256.txt" -o "$T/SHASUMS256.txt"
  nome=$(grep -oE "node-v22\.[0-9]+\.[0-9]+-linux-$arq\.tar\.gz" "$T/SHASUMS256.txt" | head -1)
  [ -n "$nome" ] || falha "não achei o Node 22 pra $arq"
  curl -fsSL "$NODE_DIST/$nome" -o "$T/$nome"
  (cd "$T" && grep " $nome\$" SHASUMS256.txt | sha256sum -c --quiet -) || falha "sha256 do Node não confere"
  rm -rf "$destino.novo" && mkdir -p "$destino.novo"
  tar -xzf "$T/$nome" -C "$destino.novo" --strip-components=1
  rm -rf "$destino" && mv "$destino.novo" "$destino"
  rm -rf "$T"
  echo "Node conferido (sha256) e instalado: $nome"
}
if [ "$CONV" = 1 ]; then
  NODEBIN=$CASA/node/bin/node
  if node22 $NODEBIN; then echo "Node próprio já instalado"; else
    passo "Node 22 próprio em $CASA/node (o Node do sistema não é tocado)"
    mkdir -p $CASA; baixar_node $CASA/node; anota $CASA/node
  fi
else
  NODEBIN=/usr/bin/node
  if ! node22 $NODEBIN; then
    passo "Node 22 (NodeSource)"
    if curl -fsSL https://deb.nodesource.com/setup_22.x -o /tmp/nodesource_setup.sh && bash /tmp/nodesource_setup.sh >/dev/null \
       && apt-get install -y -qq nodejs >/dev/null && node22 $NODEBIN; then :; else
      passo "Node 22 (binário oficial do nodejs.org)"
      baixar_node /usr/local/lib/nodejs
      ln -sf /usr/local/lib/nodejs/bin/node /usr/bin/node; ln -sf /usr/local/lib/nodejs/bin/npm /usr/bin/npm
    fi
  fi
fi
node22 $NODEBIN || falha "Node 22.13+ não ficou instalado"
echo "Node do Imobily: $NODEBIN $($NODEBIN -v)"

# ---------------------------------------------------------------- usuário e pastas
passo "usuário imobily e pastas"
id imobily >/dev/null 2>&1 || { useradd --system --create-home --home-dir $CASA --shell /usr/sbin/nologin imobily; anota "usuário do sistema: imobily"; }
for d in $CASA $DADOS /var/backups/imobily; do [ -d $d ] || anota $d; done
mkdir -p $CASA $DADOS /var/backups/imobily
chown imobily:imobily $CASA $DADOS && chmod 750 $DADOS && chmod 700 /var/backups/imobily

# ---------------------------------------------------------------- baixar, conferir, decifrar
passo "baixando o pacote v$VERSAO"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
curl -fsSL "$BASE/v$VERSAO/SHA256SUMS" -o "$TMP/SHA256SUMS" || falha "versão $VERSAO não encontrada"
PARTES=$(grep -oE "imobily-[0-9A-Za-z._-]+\.tgz\.enc\.parte[0-9]+$" "$TMP/SHA256SUMS" | sort)
[ -n "$PARTES" ] || falha "SHA256SUMS sem partes"
for p in $PARTES; do curl -fsSL "$BASE/v$VERSAO/$p" -o "$TMP/$p"; done
(cd "$TMP" && grep -E "\.parte[0-9]+$" SHA256SUMS | sha256sum -c --quiet -) || falha "sha256 das partes não confere"
INTEIRO=$(grep -oE "imobily-[0-9A-Za-z._-]+\.tgz\.enc$" "$TMP/SHA256SUMS" | head -1)
(cd "$TMP" && for p in $PARTES; do cat "$p"; done > "$INTEIRO" && grep " $INTEIRO\$" SHA256SUMS | sha256sum -c --quiet -) || falha "sha256 do pacote inteiro não confere"
echo "sha256 conferido ($(echo $PARTES | wc -w) parte(s))"
mkdir "$TMP/codigo"
IMOBILY_SENHA="$SENHA" openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -pass env:IMOBILY_SENHA -in "$TMP/$INTEIRO" \
  | tar -xz -C "$TMP/codigo" || falha "não abriu: senha do pacote errada?"
[ -f "$TMP/codigo/server.js" ] && [ -f "$TMP/codigo/scripts/atualizar.sh" ] || falha "pacote sem o Imobily dentro"
echo "pacote aberto: Imobily $($NODEBIN -p "require('$TMP/codigo/package.json').version")"

# ---------------------------------------------------------------- código: repositório local (o atualizar.sh faz git pull dele)
passo "código em $APP"
GIT="sudo -u imobily git -c user.name=instalador -c user.email=instalador@localhost"
[ -d $ORIGEM/.git ] || { mkdir -p $ORIGEM && chown imobily:imobily $ORIGEM && sudo -u imobily git -C $ORIGEM init -q -b main; anota $ORIGEM; }
rsync -a --delete --exclude .git "$TMP/codigo/" $ORIGEM/ && chown -R imobily:imobily $ORIGEM
$GIT -C $ORIGEM add -A
if $GIT -C $ORIGEM diff --cached --quiet && $GIT -C $ORIGEM rev-parse -q --verify HEAD >/dev/null; then
  echo "código já está na v$VERSAO"
else
  $GIT -C $ORIGEM commit -q -m "Imobily v$VERSAO"; echo "versão v$VERSAO registrada"
fi
[ -d $APP/.git ] || { sudo -u imobily git clone -q $ORIGEM $APP; anota $APP; }

# ---------------------------------------------------------------- portas
porta_livre() { [ -z "$(ss -ltnH "sport = :$1" 2>/dev/null)" ]; }
porta_nossa() { local pid; pid=$(systemctl show -p MainPID --value imobily 2>/dev/null || true); [ -n "$pid" ] && [ "$pid" != 0 ] && ss -ltnpH "sport = :$1" 2>/dev/null | grep -q "pid=$pid,"; }
EVITAR=" 3000 9093 3478 5038 8088 8089 "   # portas conhecidas da TechSend/Asterisk/turn, mesmo se estiverem livres agora
if [ "$CONV" = 1 ]; then
  if [ -n "$E_PORTA" ] && { porta_livre "$E_PORTA" || porta_nossa "$E_PORTA"; }; then PORTA=$E_PORTA; else
    PORTA=""; for p in $(seq 3100 3199); do [[ "$EVITAR" == *" $p "* ]] && continue; porta_livre $p && { PORTA=$p; break; }; done
    [ -n "$PORTA" ] || falha "nenhuma porta livre pro Node do Imobily"
  fi
else
  PORTA=3000
fi
echo "Node do Imobily na porta $PORTA"

# ---------------------------------------------------------------- configuração (/etc/imobily.env)
passo "configuração"
DOMINIO="$E_DOMINIO"; [ -n "$DOMINIO_ARG" ] && DOMINIO="$DOMINIO_ARG"
IP=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -1)
[ -n "$IP" ] || IP=$(hostname -I | awk '{print $1}')
if [ -n "$DOMINIO" ]; then PLAT=$DOMINIO; else PLAT="$IP.sslip.io"; fi
SEGURO=0; [ -n "$DOMINIO" ] && [ -d /etc/letsencrypt/live/admin.$DOMINIO ] && SEGURO=1
# convivência sem nginx: o Node responde direto na porta (todas as interfaces)
NHOST=127.0.0.1; PROXY=1
[ "$CONV" = 1 ] && [ "$TEM_NGINX" = 0 ] && { NHOST=0.0.0.0; PROXY=0; }
# nomes com HTTPS válido agora (certificado do Imobily, admin.<domínio>, e o da vitrine): o Imobily só monta link https
# pra eles; o resto (ex.: raiz e demo sem certificado) vai em http, que funciona, em vez de abrir com aviso de certificado
cert_validos() { # $1 = pasta live do certificado; nada se não existe, já venceu ou está ilegível
  local f=$1/cert.pem
  { [ -f $f ] && openssl x509 -checkend 0 -noout -in $f >/dev/null 2>&1 && openssl x509 -noout -in $1/fullchain.pem >/dev/null 2>&1 && [ -s $1/privkey.pem ]; } || return 0
  openssl x509 -noout -text -in $f 2>/dev/null | grep -o 'DNS:[^,[:space:]]*' | sed 's/^DNS://' | sort -u | tr '\n' ' ' | sed 's/ *$//' || true
}
# da vitrine só conta o nome que o nginx serve mesmo em https (bloco 443 do arquivo dela) com certificado válido
vit_servidos() { local f=/etc/nginx/sites-available/imobily-vitrine n v; [ -f $f ] || return 0; v=" $(cert_validos /etc/letsencrypt/live/imobily-vitrine-$DOMINIO) "
  for n in $(awk '/listen 443/{a=1} a && $1=="server_name"{for(i=2;i<=NF;i++){gsub(/;/,"",$i); print $i}; a=0}' $f); do [[ "$v" == *" $n "* ]] && echo $n; done; return 0; }
nomes_https() { [ -n "$DOMINIO" ] && [ "$TEM_NGINX" = 1 ] || return 0; echo $(cert_validos /etc/letsencrypt/live/admin.$DOMINIO) $(vit_servidos) | tr ' ' '\n' | sed '/^$/d' | sort -u | tr '\n' ',' | sed 's/,$//'; }
escrever_env() {
  [ -f $ENVF ] || anota $ENVF
  local hn=""; [ -n "$DOMINIO" ] && [ "$TEM_NGINX" = 1 ] && hn="HTTPS_NOMES=$(nomes_https)"
  cat > $ENVF <<EOF
# gerado por instalar-imobily.sh — sem senha aqui
PORT=$PORTA
HOST=$NHOST
PLATAFORMA_DOMINIO=$PLAT
PLATAFORMA_HOST_SUPER=admin.$PLAT
PASTA_DADOS=$DADOS
ATRAS_DE_PROXY=$PROXY
COOKIE_SEGURO=$1
$hn
EOF
  chmod 640 $ENVF && chown root:imobily $ENVF
}
escrever_env $SEGURO
echo "plataforma: $PLAT"

# porta do nginx do Imobily: 80 (servidor novo, ou com domínio) ou uma porta livre só dele (convivência sem domínio)
NPORTA=80
if [ "$CONV" = 1 ] && [ -z "$DOMINIO" ]; then
  if [ -n "$E_NPORTA" ] && [ "$E_NPORTA" != 80 ] && [ -f $NGX ] && grep -q "listen $E_NPORTA" $NGX; then NPORTA=$E_NPORTA; else
    NPORTA=""; for p in $(seq 8090 8099); do [[ "$EVITAR" == *" $p "* ]] && continue; porta_livre $p && { NPORTA=$p; break; }; done
    [ -n "$NPORTA" ] || falha "nenhuma porta livre (8090-8099) pro nginx do Imobily"
  fi
fi
[ -f $ESTADO ] || anota $ESTADO
printf 'DOMINIO=%s\nCONVIVENCIA=%s\nPORTA=%s\nNGINX_PORTA=%s\n' "$DOMINIO" "$CONV" "$PORTA" "$NPORTA" > $ESTADO

# ---------------------------------------------------------------- serviço systemd
passo "serviço systemd"
[ -f /etc/systemd/system/imobily.service ] || anota /etc/systemd/system/imobily.service
LIMITES=""; [ "$CONV" = 1 ] && LIMITES=$'MemoryMax=600M\nNice=10'
cat > /etc/systemd/system/imobily.service <<EOF
[Unit]
Description=Imobily
After=network.target

[Service]
User=imobily
Group=imobily
WorkingDirectory=$APP
EnvironmentFile=$ENVF
ExecStart=$NODEBIN server.js
Restart=always
RestartSec=3
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=$DADOS
PrivateTmp=true
$LIMITES

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q imobily

# ---------------------------------------------------------------- testes + atualização de todas as instâncias + reinício
# O atualizar.sh do projeto chama "node" e confere a porta 3000; aqui ele roda com o Node e a porta do Imobily.
passo "atualizar.sh do projeto (git pull, testes, backup e migração de cada imobiliária, reinício)"
ATU=$CASA/atualizar-local.sh
[ -f $ATU ] || anota $ATU
sed -e "s#sudo -u imobily node #sudo -u imobily $NODEBIN #g" -e "s#; node scripts/#; $NODEBIN scripts/#g" \
    -e "s#127\.0\.0\.1:3000#127.0.0.1:$PORTA#g" $APP/scripts/atualizar.sh > $ATU
if grep -qE "(^|[ ;])node " $ATU; then falha "atualizar.sh mudou de formato; revise $ATU"; fi
nice -n 10 bash $ATU

# ---------------------------------------------------------------- nginx
passo "nginx"
if [ "$TEM_NGINX" = 0 ]; then
  echo "AVISO: este servidor não tem nginx. O Imobily responde direto no Node, porta $PORTA."
else
  MARCA="# imobily-plataforma: $PLAT porta $NPORTA"
  if [ -f $NGX ] && grep -qxF "$MARCA" $NGX; then
    echo "nginx do Imobily já configurado (mantido, inclusive o HTTPS do certbot)"
  else
    bloco() { # $1 = listen extra (default_server), $2 = server_name, $3 = Host enviado ao Node
      cat <<EOF
server {
    listen $NPORTA$1;${V6:+
    listen [::]:$NPORTA$1;}
    server_name $2;
    client_max_body_size 120m;
    location / {
        proxy_pass http://127.0.0.1:$PORTA;
        proxy_set_header Host $3;
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_read_timeout 300s;
    }
}
EOF
    }
    ANTES=""; [ -f $NGX ] && ANTES=$(cat $NGX)
    {
      echo "$MARCA"
      if [ -n "$DOMINIO" ]; then bloco "" "$DOMINIO *.$DOMINIO" '$host'
      else
        # sem domínio: *.IP.sslip.io abre cada conta e o super admin; o IP puro abre a Mari
        bloco "" "*.$PLAT" '$host'
        bloco " default_server" "_" "maricabral.$PLAT"
      fi
    } > $NGX
    anota $NGX
    [ -L $NGX_LINK ] || { ln -s $NGX $NGX_LINK; anota $NGX_LINK; }
    if [ "$CONV" = 0 ] && [ -L /etc/nginx/sites-enabled/default ]; then rm -f /etc/nginx/sites-enabled/default; anota "removido: /etc/nginx/sites-enabled/default (link)"; fi
    if ! nginx -t -q 2>/tmp/imobily-nginx-t.log; then
      cat /tmp/imobily-nginx-t.log
      if [ -n "$ANTES" ]; then echo "$ANTES" > $NGX; else rm -f $NGX $NGX_LINK; fi
      falha "nginx -t falhou com o site do Imobily; o arquivo novo foi desfeito e o nginx NÃO foi recarregado"
    fi
  fi
  # nunca recarrega (nem reinicia) o nginx com a configuração do disco quebrada: o que está no ar segue no ar
  if ! nginx -t -q 2>/tmp/imobily-nginx-t.log; then
    cat /tmp/imobily-nginx-t.log
    echo "AVISO: nginx -t falha (veja acima); o nginx NÃO foi recarregado e segue com a configuração que já estava no ar"
  elif [ "$CONV" = 1 ]; then
    if systemctl is-active -q nginx; then systemctl reload nginx; else echo "AVISO: nginx não está ativo; não foi recarregado"; fi
  else
    systemctl enable -q nginx; systemctl reload nginx 2>/dev/null || systemctl restart nginx
  fi
fi

# ---------------------------------------------------------------- firewall e fail2ban
if [ "$CONV" = 1 ]; then
  passo "firewall (convivência: ufw e fail2ban não são alterados)"
  ABRIR=""; [ "$TEM_NGINX" = 1 ] && [ "$NPORTA" != 80 ] && ABRIR=$NPORTA; [ "$TEM_NGINX" = 0 ] && ABRIR=$PORTA
  if [ -n "$ABRIR" ] && command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then
    if ufw status | grep -qE "^$ABRIR/tcp +ALLOW"; then echo "ufw já libera $ABRIR/tcp"; else ufw allow $ABRIR/tcp >/dev/null; anota "regra ufw: allow $ABRIR/tcp"; echo "ufw: liberada a porta $ABRIR/tcp"; fi
  else
    echo "nada a fazer"
  fi
else
  passo "firewall (ufw 22, 80, 443) e fail2ban"
  ufw allow 22/tcp >/dev/null; ufw allow 80/tcp >/dev/null; ufw allow 443/tcp >/dev/null
  ufw --force enable >/dev/null
  ufw status | sed -n '1,12p'
  cat > /etc/fail2ban/jail.d/imobily.local <<'EOF'
[sshd]
enabled = true
backend = systemd
maxretry = 5
findtime = 10m
bantime = 1h
EOF
  systemctl enable -q fail2ban
  systemctl restart fail2ban
  sleep 2
  fail2ban-client status sshd | sed -n '1,3p'
  anota "ufw ativo (22, 80, 443)" /etc/fail2ban/jail.d/imobily.local
fi

# ---------------------------------------------------------------- backup diário do Imobily (7 dias), separado de tudo
passo "backup diário do Imobily"
[ -f /usr/local/sbin/imobily-backup ] || anota /usr/local/sbin/imobily-backup /etc/cron.d/imobily-backup
cat > /usr/local/sbin/imobily-backup <<EOF
#!/usr/bin/env bash
# cópia diária de /var/lib/imobily em /var/backups/imobily (bancos com VACUUM INTO, sem parar o sistema); guarda 7 dias
set -euo pipefail
NODEBIN=$NODEBIN
EOF
cat >> /usr/local/sbin/imobily-backup <<'EOF'
DESTINO=/var/backups/imobily; DADOS=/var/lib/imobily
DIA=$(date +%Y-%m-%d); T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
rsync -a --exclude 'backups/' --exclude '*.db' --exclude '*.db-wal' --exclude '*.db-shm' "$DADOS/" "$T/"
cd "$DADOS"
find . -name '*.db' -not -path '*/backups/*' | while read -r f; do
  mkdir -p "$T/$(dirname "$f")"
  "$NODEBIN" --no-warnings -e 'const {DatabaseSync}=require("node:sqlite");const d=new DatabaseSync(process.argv[1],{readOnly:true});d.prepare("VACUUM INTO ?").run(process.argv[2]);d.close()' "$f" "$T/$f"
done
tar -czf "$DESTINO/imobily-$DIA.tgz" -C "$T" .
chmod 600 "$DESTINO/imobily-$DIA.tgz"
find "$DESTINO" -name 'imobily-*.tgz' -mtime +6 -delete
EOF
chmod 750 /usr/local/sbin/imobily-backup
echo "17 3 * * * root nice -n 10 /usr/local/sbin/imobily-backup >> /var/log/imobily-backup.log 2>&1" > /etc/cron.d/imobily-backup
chmod 644 /etc/cron.d/imobily-backup
systemctl is-active -q cron || { systemctl enable -q cron && systemctl start cron; }
nice -n 10 /usr/local/sbin/imobily-backup && echo "backup de hoje: $(ls -1 /var/backups/imobily | tail -1) ($(tar -tzf /var/backups/imobily/imobily-$(date +%Y-%m-%d).tgz | grep -c '\.db$') banco(s))"

# ---------------------------------------------------------------- contas: super admin e Mari (senha digitada na tela)
passo "contas"
COMO_IMOBILY="sudo -u imobily bash -c"
CARREGA="set -a; . $ENVF; set +a; cd $APP;"
TEM_SUPER=$($COMO_IMOBILY "$CARREGA $NODEBIN --no-warnings -e 'const {DatabaseSync}=require(\"node:sqlite\");const d=new DatabaseSync(process.env.PASTA_DADOS+\"/central.db\");console.log(d.prepare(\"SELECT count(*) n FROM usuarios WHERE papel=?\").get(\"super\").n)'" 2>/dev/null || echo 0)
TEM_MARI=0; [ -f $DADOS/instancias/maricabral/imobily.db ] && TEM_MARI=1
CONTAS_OK=1
if [ "$TEM_SUPER" != 0 ] && [ "$TEM_MARI" = 1 ]; then
  echo "super admin e Mari já existem (mantidos)"
elif [ "$TEM_TTY" = 0 ]; then
  CONTAS_OK=0
  echo "SEM TERMINAL: as contas não foram criadas. Rode de novo com ssh -t (o comando é o mesmo)."
else
  if [ "$TEM_SUPER" = 0 ]; then
    EMAIL_SUPER=""
    while ! [[ "$EMAIL_SUPER" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]; do read -r -p "E-mail de contato do super admin (o usuário de entrar é: admin): " EMAIL_SUPER; done
    echo "Senha do SUPER ADMIN, usuário admin (mínimo 10 caracteres):"
    for t in 1 2 3; do $COMO_IMOBILY "$CARREGA $NODEBIN scripts/instalar.js super --email '$EMAIL_SUPER' --nome 'Equipe Disthopic' --usuario admin" && break; [ $t = 3 ] && falha "super admin não criado"; done
  fi
  if [ "$TEM_MARI" = 0 ]; then
    # a conta da imobiliária nasce com usuário mariadmin e senha provisória (troca obrigatória no primeiro acesso)
    $COMO_IMOBILY "$CARREGA $NODEBIN scripts/instalar.js mari --email '$EMAIL_MARI'" || falha "conta da Mari não criada"
    touch $DADOS/.usuarios-padrao-1
  fi
fi
# instalações antigas (contas criadas por e-mail e senha digitada): uma única vez, passa pro padrão de usuário
if [ ! -f $DADOS/.usuarios-padrao-1 ] && [ "$CONTAS_OK" = 1 ] && [ -f $DADOS/instancias/maricabral/imobily.db ]; then
  $COMO_IMOBILY "$CARREGA $NODEBIN scripts/usuarios.js super admin" || falha "usuário do super admin não definido"
  $COMO_IMOBILY "$CARREGA $NODEBIN scripts/usuarios.js padrao maricabral mariadmin" || falha "usuário da Mari não definido"
  touch $DADOS/.usuarios-padrao-1
  echo "usuários no padrão: super = admin (senha de sempre) | Mari = mariadmin (senha provisória, troca no primeiro acesso)"
fi

# ---------------------------------------------------------------- demonstração da página de venda
# Instância "demo" com marca FICTÍCIA (Imobiliária Modelo): criada se não existir e mantida igual a cada execução
# (rodar de novo não grava nada). Nunca toca na Mari nem em outra imobiliária; se já existir uma "demo" que é imobiliária
# de verdade, não mexe. Sem a demo, a página de venda só esconde os cartões de demonstração.
DEMO_SITUACAO=""
if [ -f $APP/scripts/instalar.js ] && grep -q garantirDemo $APP/scripts/instalar.js; then
  passo "demonstração da página de venda"
  TINHA_DEMO=0; [ -f $DADOS/instancias/demo/imobily.db ] && TINHA_DEMO=1
  DEMO_SAIDA=$($COMO_IMOBILY "$CARREGA $NODEBIN --no-warnings scripts/instalar.js demo" 2>&1 || true)
  DEMO_SITUACAO=$(echo "$DEMO_SAIDA" | grep -m1 '^DEMO-' || echo "AVISO: a demonstração não ficou pronta (o resto da instalação está ok)")
  echo "$DEMO_SITUACAO"
  [ "$TINHA_DEMO" = 0 ] && [ -f $DADOS/instancias/demo/imobily.db ] && anota "$DADOS/instancias/demo (demonstração)"
fi

# DNS: IPs deste servidor e pra onde um nome aponta (A e AAAA; o IPv4 "mapeado" do getent ahostsv6 não conta)
IPS_LOCAIS=" $(hostname -I 2>/dev/null) "
ips_v4() { getent ahostsv4 "$1" 2>/dev/null | awk '{print $1}' | sort -u | tr '\n' ' ' | sed 's/ *$//' || true; }
ips_v6() { getent ahostsv6 "$1" 2>/dev/null | awk '{print $1}' | { grep -v '^::ffff:' || true; } | sort -u | tr '\n' ' ' | sed 's/ *$//' || true; }
# o nome aponta SÓ pra este servidor (tem A e todo A/AAAA dele é daqui)
dns_aqui() { local ip v4; v4=$(ips_v4 "$1"); [ -n "$v4" ] || return 1; for ip in $v4 $(ips_v6 "$1"); do [[ "$IPS_LOCAIS" == *" $ip "* ]] || return 1; done; }
# nomes do certificado do Imobily (o mesmo da 1.1.0i): super e Mari. A raiz (página de venda), o www e a demo têm
# arquivo e certificado próprios (vitrine, abaixo): um nome novo sem DNS, ou um certbot que falha, nunca mexe neste.
NOMES_TLS=""
[ -n "$DOMINIO" ] && NOMES_TLS="admin.$DOMINIO maricabral.$DOMINIO"
TLS_ARGS=""; for n in $NOMES_TLS; do TLS_ARGS="$TLS_ARGS -d $n"; done
# ---------------------------------------------------------------- HTTPS (só com domínio, nginx e certbot já presentes)
if [ -n "$DOMINIO" ] && [ "$SEGURO" = 0 ] && [ "$TEM_NGINX" = 1 ]; then
  passo "HTTPS"
  if ! command -v certbot >/dev/null; then
    echo "AVISO: certbot não existe neste servidor; o Imobily segue em http."
  else
    CP=$(mktemp); cp $NGX $CP
    if certbot --nginx $TLS_ARGS --non-interactive --agree-tos --register-unsafely-without-email --redirect; then
      escrever_env 1; systemctl restart imobily; SEGURO=1; anota "certificado: /etc/letsencrypt/live/admin.$DOMINIO"
    else
      echo "AVISO: certbot falhou; o Imobily segue em http."
    fi
    if ! nginx -t -q 2>/dev/null; then
      cp $CP $NGX
      if nginx -t -q 2>/dev/null; then systemctl reload nginx; echo "o site do Imobily voltou ao http (nginx ok)"
      else echo "AVISO: o nginx -t falha por outro motivo (não é o arquivo do Imobily); o nginx NÃO foi recarregado. Confira com: nginx -t"; fi
    fi
    rm -f $CP
  fi
fi

# ---------------------------------------------------------------- vitrine: página de venda (raiz), www e demonstração
# Arquivo próprio no nginx (imobily-vitrine) e certificado próprio (imobily-vitrine-<domínio>, certbot certonly --webroot,
# que não edita o nginx). O certificado do Imobily (admin e maricabral) e o HTTPS deles não são tocados. Do arquivo do
# Imobily só sai o nome raiz do server_name (dois blocos com o mesmo nome: o nginx ignora o segundo). Toda gravação:
# nginx -t antes; se falhar, os dois arquivos voltam ao que eram e o nginx NÃO é recarregado.
# Sem certificado (limite do Let's Encrypt, DNS, rede, certbot ausente ou vencido) os três seguem em http, e o Imobily monta
# os links deles em http (HTTPS_NOMES em $ENVF). Rodar de novo: tenta o certificado de novo; com tudo certo, não muda nada.
VIT_SITUACAO=""
if [ -n "$DOMINIO" ] && [ "$TEM_NGINX" = 1 ]; then
  passo "página de venda e demonstração: nginx e HTTPS"
  VIT_NGX=/etc/nginx/sites-available/imobily-vitrine; VIT_LINK=/etc/nginx/sites-enabled/imobily-vitrine
  VIT_CERT=imobily-vitrine-$DOMINIO; VIT_LIVE=/etc/letsencrypt/live/imobily-vitrine-$DOMINIO; VIT_ACME=/var/lib/imobily-acme
  CERTBOT="${IMOBILY_CERTBOT:-certbot}"
  VIT_NOMES="$DOMINIO www.$DOMINIO demo.$DOMINIO"
  VIT_RE=$(echo "$VIT_NOMES" | sed 's/[.]/\\./g; s/ /|/g')
  VIT_OUTRO=$(grep -RlsE "server_name[^;]*[[:space:]]($VIT_RE)[[:space:]]*[;[:space:]]" /etc/nginx/sites-enabled/ /etc/nginx/conf.d/ 2>/dev/null | grep -vE "/imobily(-vitrine)?\$" | head -1 || true)
  # arquivo do Imobily sem o nome raiz (só nas linhas server_name; o resto, inclusive o HTTPS do certbot, igual)
  vit_principal() {
    awk -v d="$DOMINIO" '{
      p = index($0, ";")
      if ($1 == "server_name" && p > 0) {
        lin = substr($0, 1, p - 1); resto = substr($0, p); n = split(lin, a, /[[:space:]]+/); out = ""; k = 0; tirou = 0
        for (i = 1; i <= n; i++) { if (a[i] == "") continue; if (a[i] == d) { tirou = 1; continue }; out = out (out == "" ? "" : " ") a[i]; k++ }
        if (!tirou || k < 2) { print; next }
        match($0, /^[[:space:]]*/); print substr($0, 1, RLENGTH) out resto
      } else print
    }' $NGX
  }
  vit_proxy() { cat <<EOF
    location / {
        proxy_pass http://127.0.0.1:$PORTA;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_read_timeout 300s;
    }
EOF
  }
  # um bloco http por nome: com certificado válido pro nome, manda pro https; sem, atende em http mesmo
  vit_conf() {
    local n tls; tls=" $(cert_validos $VIT_LIVE) "
    echo "# imobily-vitrine: $VIT_NOMES (gerado pelo instalar-imobily.sh; o instalador regrava igual)"
    for n in $VIT_NOMES; do
      cat <<EOF
server {
    listen 80;${V6:+
    listen [::]:80;}
    server_name $n;
    client_max_body_size 120m;
    location ^~ /.well-known/acme-challenge/ {
        root $VIT_ACME;
        default_type text/plain;
    }
EOF
      if [[ "$tls" == *" $n "* ]]; then echo "    location / {"; echo '        return 301 https://$host$request_uri;'; echo "    }"; else vit_proxy; fi
      echo "}"
    done
    tls=$(echo $tls)
    [ -n "$tls" ] || return 0
    cat <<EOF
server {
    listen 443 ssl;${V6:+
    listen [::]:443 ssl;}
    server_name $tls;
    ssl_certificate $VIT_LIVE/fullchain.pem;
    ssl_certificate_key $VIT_LIVE/privkey.pem;
EOF
    [ -f /etc/letsencrypt/options-ssl-nginx.conf ] && echo "    include /etc/letsencrypt/options-ssl-nginx.conf;"
    [ -f /etc/letsencrypt/ssl-dhparams.pem ] && echo "    ssl_dhparam /etc/letsencrypt/ssl-dhparams.pem;"
    echo "    client_max_body_size 120m;"
    vit_proxy
    echo "}"
  }
  # grava os dois arquivos só se mudou; nginx -t antes do reload; se falhar, volta os dois e não recarrega
  vit_aplicar() {
    local novo princ antes="" pantes; novo=$(vit_conf); princ=$(vit_principal); pantes=$(cat $NGX)
    [ -f $VIT_NGX ] && antes=$(cat $VIT_NGX)
    if [ "$novo" = "$antes" ] && [ "$princ" = "$pantes" ] && [ -L $VIT_LINK ]; then return 0; fi
    [ -f $VIT_NGX ] || anota $VIT_NGX
    printf '%s\n' "$novo" > $VIT_NGX
    [ "$princ" = "$pantes" ] || { printf '%s\n' "$princ" > $NGX; anota "$NGX (sem o nome raiz $DOMINIO, que passou pro $VIT_NGX)"; }
    [ -L $VIT_LINK ] || { ln -s $VIT_NGX $VIT_LINK; anota $VIT_LINK; }
    if ! nginx -t -q 2>/tmp/imobily-nginx-t.log; then
      cat /tmp/imobily-nginx-t.log
      printf '%s\n' "$pantes" > $NGX
      if [ -n "$antes" ]; then printf '%s\n' "$antes" > $VIT_NGX; else rm -f $VIT_NGX $VIT_LINK; fi
      echo "AVISO: nginx -t recusou a configuração; os arquivos voltaram ao que eram e o nginx NÃO foi recarregado"
      return 1
    fi
    if systemctl is-active -q nginx; then systemctl reload nginx; echo "nginx: $VIT_NGX gravado e recarregado"; else echo "AVISO: nginx não está ativo; não foi recarregado"; fi
  }
  if ! grep -qxF "# imobily-plataforma: $PLAT porta $NPORTA" $NGX 2>/dev/null; then VIT_SITUACAO="parado: o arquivo do Imobily no nginx não é o esperado; nada foi mudado"
  elif [ -n "$VIT_OUTRO" ]; then VIT_SITUACAO="parado: o nginx já tem outro site com um destes nomes ($VIT_OUTRO); nada foi mudado"
  else
    [ -d $VIT_ACME/.well-known/acme-challenge ] || { mkdir -p $VIT_ACME/.well-known/acme-challenge; chmod -R 755 $VIT_ACME; anota $VIT_ACME; }
    if ! vit_aplicar; then VIT_SITUACAO="parado: nginx -t recusou (nada mudou; a página de venda segue como estava)"
    else
      FALTA=""; for n in $VIT_NOMES; do [[ " $(cert_validos $VIT_LIVE) " == *" $n "* ]] || FALTA="$FALTA $n"; done
      if [ -z "$FALTA" ]; then VIT_SITUACAO="https: $(cert_validos $VIT_LIVE) (certificado mantido)"
      elif ! command -v $CERTBOT >/dev/null; then VIT_SITUACAO="http (sem certbot neste servidor)"
      else
        # só pede pros nomes cujo DNS aponta pra cá e cujo pedido chega neste nginx
        PRONTOS=""; TK=imobily-teste-$(openssl rand -hex 8); echo "$TK" > $VIT_ACME/.well-known/acme-challenge/$TK; chmod 644 $VIT_ACME/.well-known/acme-challenge/$TK
        for n in $VIT_NOMES; do
          if ! dns_aqui $n; then echo "DNS de $n não aponta só pra cá; fica em http"
          # (o reload do nginx não é instantâneo: até 10 tentativas)
          elif ! ( for t in $(seq 1 10); do [ "$(curl -s --max-time 10 http://$n/.well-known/acme-challenge/$TK || true)" = "$TK" ] && exit 0; sleep 1; done; exit 1 ); then echo "http://$n não chega neste nginx; fica em http"
          else PRONTOS="$PRONTOS $n"; fi
        done
        rm -f $VIT_ACME/.well-known/acme-challenge/$TK
        if [ -z "$PRONTOS" ]; then VIT_SITUACAO="http (nenhum nome pronto pro certificado)"
        else
          DARGS=""; for n in $PRONTOS; do DARGS="$DARGS -d $n"; done
          echo "pedindo o certificado HTTPS (Let's Encrypt) pra:$PRONTOS"
          if $CERTBOT certonly --webroot -w $VIT_ACME --cert-name $VIT_CERT $DARGS --non-interactive --agree-tos --register-unsafely-without-email --keep-until-expiring --expand --deploy-hook "nginx -t -q && systemctl reload nginx"; then
            anota "certificado: $VIT_LIVE"
          else
            echo "AVISO: o certbot não emitiu o certificado da página de venda/demonstração (limite do Let's Encrypt, DNS ou rede). Eles seguem em http, com links em http; o HTTPS do super admin e da Mari não mudou. Rode o mesmo comando mais tarde pra tentar de novo."
          fi
          if ! vit_aplicar; then VIT_SITUACAO="parado: nginx -t recusou o HTTPS da vitrine (voltou o anterior, em http)"
          elif [ -n "$(cert_validos $VIT_LIVE)" ]; then VIT_SITUACAO="https: $(cert_validos $VIT_LIVE)"
          else VIT_SITUACAO="http (sem certificado válido)"; fi
        fi
      fi
    fi
  fi
  echo "vitrine: $VIT_SITUACAO"
fi
# o Imobily precisa saber quais nomes abrem em https (links da página de venda e da demo)
if [ -n "$DOMINIO" ] && [ "$TEM_NGINX" = 1 ] && [ "$(sed -n 's/^HTTPS_NOMES=//p' $ENVF)" != "$(nomes_https)" ]; then
  escrever_env $SEGURO; systemctl restart imobily
  for t in $(seq 1 30); do curl -sf -o /dev/null -H "Host: admin.$PLAT" http://127.0.0.1:$PORTA/saude && break; sleep 1; done
  echo "links em https: $(nomes_https)"
fi

# ---------------------------------------------------------------- conferência final
passo "conferência"
sleep 1
P=http; [ "$SEGURO" = 1 ] && P=https
if [ "$TEM_NGINX" = 1 ]; then ALVO=http://127.0.0.1:$NPORTA; else ALVO=http://127.0.0.1:$PORTA; fi
# com HTTPS ligado o nginx manda o http pro https (301): aí a conferência vai pelo https, direto neste servidor
codigo() {
  local c=""
  if [ "$SEGURO" = 1 ] && [ "$TEM_NGINX" = 1 ]; then c=$(curl -sk -o /dev/null -w '%{http_code}' --resolve "$1:443:127.0.0.1" "https://$1$2" || true); fi
  if [ "$c" != 200 ]; then
    c=$(curl -s -o /dev/null -w '%{http_code}' -H "Host: $1" "$ALVO$2" || true)
    # http respondendo 301 = nginx mandando pro https: o site está de pé
    [ "$c" = 301 ] && [ "$SEGURO" = 1 ] && c=200
  fi
  echo "$c"
}
C=$(codigo "admin.$PLAT" /saude)
[ "$C" = 200 ] || falha "o Imobily não respondeu (saúde: $C)"
if [ -f $DADOS/instancias/maricabral/imobily.db ]; then
  C=$(codigo "maricabral.$PLAT" /)
  # com o domínio próprio no ar, o site no endereço da plataforma responde 301 pra ele (a home no domínio é conferida mais abaixo)
  DV=""; [ "$C" = 301 ] && [ -f $APP/scripts/dominio.js ] && DV=$($COMO_IMOBILY "$CARREGA $NODEBIN --no-warnings scripts/dominio.js ver maricabral" 2>/dev/null || true)
  if [[ "$DV" == *"principal no ar: sim"* ]]; then
    echo "home da Mari: 301 pro domínio próprio (no ar)"
  else
    [ "$C" = 200 ] || falha "home da Mari respondeu $C"
    echo "home da Mari: 200"
  fi
fi
if [ -n "$DOMINIO" ]; then
  W=$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' -H "Host: www.$PLAT" "$ALVO/" || true)
  echo "página de venda: $(codigo "$PLAT" /) | demonstração: $(codigo "demo.$PLAT" /) | www: $W"
  [ -n "$VIT_SITUACAO" ] && echo "página de venda e demonstração: $VIT_SITUACAO"
fi
# importação do site antigo da Mari (opcional: --importar=site). Só contagens na tela; falha aqui não desfaz a instalação.
if [ -n "$IMPORTAR" ] && [ -f $DADOS/instancias/maricabral/imobily.db ]; then
  passo "importando os imóveis de $IMPORTAR (pode levar alguns minutos por causa das fotos)"
  if dns_aqui "$IMPORTAR"; then
    # o domínio antigo já aponta pra cá: o WordPress não está mais nesse endereço (nada a importar, nada mudado)
    echo "pulado: $IMPORTAR já aponta pra este servidor (o site antigo não responde mais nesse endereço)"
  else
    # já importados antes: roda de novo só pra completar (endereço antigo de cada anúncio, pro 301; anúncio novo entra
    # como rascunho). Não republica o que a Mari tirou do ar. Primeira importação: publica, como sempre.
    JA_WP=$(sudo -u imobily $NODEBIN --no-warnings -e 'const {DatabaseSync}=require("node:sqlite");const d=new DatabaseSync(process.argv[1],{readOnly:true});console.log(d.prepare("SELECT count(*) n FROM imoveis WHERE origem=?").get("wordpress").n)' $DADOS/instancias/maricabral/imobily.db 2>/dev/null || echo 0)
    PUB="--publicar"; [ "$JA_WP" != 0 ] && PUB=""
    [ -z "$PUB" ] && echo "já importados antes: $JA_WP (só completa o que falta; não republica nada)"
    sudo -u imobily bash -c "set -a; . $ENVF; set +a; cd $APP; nice -n 10 $NODEBIN --no-warnings scripts/importar.js maricabral '$IMPORTAR' $PUB" || echo "AVISO: a importação não terminou (o resto da instalação está ok)"
  fi
fi

# textos da Mari tirados do site antigo e postagens de exemplo em Novidades. Os dois só preenchem o que está vazio; rodar de novo não muda nada.
if [ -f $DADOS/instancias/maricabral/imobily.db ] && [ ! -f $DADOS/.textos-mari-1 ]; then
  passo "textos e novidades da Mari (uma vez só; depois disso o que ela apagar fica apagado)"
  for s in textos-iniciais novidades-exemplo; do
    if [ -f $APP/scripts/$s.js ]; then sudo -u imobily bash -c "set -a; . $ENVF; set +a; cd $APP; $NODEBIN --no-warnings scripts/$s.js maricabral" || echo "AVISO: $s não terminou (o resto da instalação está ok)"; fi
  done
  [ -f $APP/scripts/textos-iniciais.js ] && touch $DADOS/.textos-mari-1
fi
# 1.1.0n: (1) corrige os dados dos imóveis que vieram do site antigo da Mari (tipo, bairro, preço...; não cria, não baixa foto, não mexe no que
# ela editou à mão; o backup de hoje já foi feito acima) e (2) liga a amostra grátis da Visita 3D no imóvel dela. Cada um roda uma vez só.
if [ -f $DADOS/instancias/maricabral/imobily.db ]; then
  if [ ! -f $DADOS/.corrigir-mari-1 ] && grep -qs -- '--corrigir' $APP/scripts/importar.js; then
    passo "correção dos imóveis importados da Mari (uma vez só; só contagens)"
    if sudo -u imobily bash -c "set -a; . $ENVF; set +a; cd $APP; nice -n 10 $NODEBIN --no-warnings scripts/importar.js maricabral '${IMPORTAR:-maricabralimobiliaria.com}' --corrigir"; then touch $DADOS/.corrigir-mari-1
    else echo "AVISO: a correção não terminou (nada foi perdido; roda de novo na próxima atualização)"; fi
  fi
  if [ -f $APP/scripts/visita-amostra.js ]; then
    passo "amostra grátis da Visita 3D da Mari (uma vez só)"
    AM_SAIDA=$(sudo -u imobily bash -c "set -a; . $ENVF; set +a; cd $APP; $NODEBIN --no-warnings scripts/visita-amostra.js maricabral" 2>&1) || AM_SAIDA="AVISO: a amostra da Visita 3D não terminou (o resto da instalação está ok)"
    echo "$AM_SAIDA"
    # ligou agora: reinicia pra página do imóvel já sair com a visita
    # visita ligada ou trocada pela versão nova: reinicia pra página do imóvel já sair com ela
    if echo "$AM_SAIDA" | grep -qE ' [1-9][0-9]* (ligada|visita\(s\) atualizada)'; then systemctl restart imobily; sleep 3; fi
    AM_CAMINHO=$(echo "$AM_SAIDA" | grep -oE '/imovel/[a-z0-9-]+' | head -1 || true)
  fi
fi
# ---------------------------------------------------------------- domínio próprio da Mari (--dominio-proprio=X)
# Arquivo próprio no nginx (nunca mexe no do Imobily nem nos outros sites). Ordem: grava X e www.X no Imobily (ainda não
# oficial) -> nginx em http (o domínio, quando apontar, já cai no site da Mari e não no site padrão deste servidor) ->
# confere o DNS -> confere que o pedido chega neste nginx -> certbot (webroot, só se faltar) -> nginx com HTTPS -> marca X
# como oficial no Imobily. Cada passo só age se algo mudou: rodar de novo não muda nada.
DP_SITUACAO=""
if [ -n "$DP" ]; then
  passo "domínio próprio: $DP"
  DP_W=www.$DP; [[ "$DP" == www.* ]] && DP_W=${DP#www.}
  DP_NGX=/etc/nginx/sites-available/imobily-dominio-$DP; DP_LINK=/etc/nginx/sites-enabled/imobily-dominio-$DP
  DP_ACME=/var/lib/imobily-acme; DP_CERT=imobily-$DP; DP_LIVE=/etc/letsencrypt/live/imobily-$DP
  CERTBOT="${IMOBILY_CERTBOT:-certbot}"
  DP_OUTRO=$(grep -RlsE "server_name[^;]*[[:space:]]($DP|$DP_W)[[:space:]]*[;[:space:]]" /etc/nginx/sites-enabled/ /etc/nginx/conf.d/ 2>/dev/null | grep -v "/imobily-dominio-$DP\$" | head -1 || true)
  if [ ! -f $DADOS/instancias/maricabral/imobily.db ]; then DP_SITUACAO="pendente: a conta da Mari ainda não existe"
  elif [ "$TEM_NGINX" = 0 ]; then DP_SITUACAO="pendente: este servidor não tem nginx"
  elif [ -n "$DP_OUTRO" ]; then DP_SITUACAO="parado: o nginx já tem outro site com $DP ($DP_OUTRO); nada foi mudado"
  elif ! $COMO_IMOBILY "$CARREGA $NODEBIN --no-warnings scripts/dominio.js ligar maricabral '$DP'"; then DP_SITUACAO="parado: o Imobily recusou o domínio (veja acima); nada foi mudado no nginx"
  else
    # nomes que o certificado atual cobre (vazio = sem certificado)
    cert_nomes() { if [ -f $DP_LIVE/cert.pem ]; then openssl x509 -noout -text -in $DP_LIVE/cert.pem 2>/dev/null | grep -o 'DNS:[^,[:space:]]*' | sed 's/^DNS://' | sort -u | tr '\n' ' ' | sed 's/ *$//' || true; fi; }
    # conteúdo do arquivo do nginx: só http (proxy pro Imobily) ou, com certificado, http->https + https (proxy)
    dp_conf() {
      local nomes_tls; nomes_tls=$(cert_nomes)
      echo "# imobily-dominio-proprio: $DP (gerado pelo instalar-imobily.sh; o instalador regrava igual)"
      cat <<EOF
server {
    listen 80;${V6:+
    listen [::]:80;}
    server_name $DP $DP_W;
    client_max_body_size 120m;
    location ^~ /.well-known/acme-challenge/ {
        root $DP_ACME;
        default_type text/plain;
    }
    location / {
EOF
      if [ -n "$nomes_tls" ]; then echo '        return 301 https://$host$request_uri;'; else cat <<EOF
        proxy_pass http://127.0.0.1:$PORTA;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_read_timeout 300s;
EOF
      fi
      echo "    }"
      echo "}"
      [ -n "$nomes_tls" ] || return 0
      cat <<EOF
server {
    listen 443 ssl;${V6:+
    listen [::]:443 ssl;}
    server_name $nomes_tls;
    ssl_certificate $DP_LIVE/fullchain.pem;
    ssl_certificate_key $DP_LIVE/privkey.pem;
EOF
      [ -f /etc/letsencrypt/options-ssl-nginx.conf ] && echo "    include /etc/letsencrypt/options-ssl-nginx.conf;"
      [ -f /etc/letsencrypt/ssl-dhparams.pem ] && echo "    ssl_dhparam /etc/letsencrypt/ssl-dhparams.pem;"
      cat <<EOF
    client_max_body_size 120m;
    location / {
        proxy_pass http://127.0.0.1:$PORTA;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_read_timeout 300s;
    }
}
EOF
    }
    # grava o arquivo só se mudou; nginx -t antes do reload; se falhar, volta o anterior e não recarrega
    dp_aplicar() {
      local novo antes=""; novo=$(dp_conf)
      [ -f $DP_NGX ] && antes=$(cat $DP_NGX)
      if [ "$novo" = "$antes" ] && [ -L $DP_LINK ]; then return 0; fi
      [ -f $DP_NGX ] || anota $DP_NGX
      printf '%s\n' "$novo" > $DP_NGX
      [ -L $DP_LINK ] || { ln -s $DP_NGX $DP_LINK; anota $DP_LINK; }
      if ! nginx -t -q 2>/tmp/imobily-nginx-t.log; then
        cat /tmp/imobily-nginx-t.log
        if [ -n "$antes" ]; then printf '%s\n' "$antes" > $DP_NGX; else rm -f $DP_NGX $DP_LINK; fi
        echo "ERRO: nginx -t falhou com o arquivo do domínio; o arquivo foi desfeito e o nginx NÃO foi recarregado"
        return 1
      fi
      if systemctl is-active -q nginx; then systemctl reload nginx; echo "nginx: $DP_NGX gravado e recarregado"; else echo "AVISO: nginx não está ativo; não foi recarregado"; fi
    }
    [ -d $DP_ACME/.well-known/acme-challenge ] || { mkdir -p $DP_ACME/.well-known/acme-challenge; chmod -R 755 $DP_ACME; anota $DP_ACME; }
    if ! dp_aplicar; then DP_SITUACAO="parado: nginx -t recusou o arquivo do domínio (nada mudou)"
    else
      # DNS: X precisa apontar só pra cá; www.X é bem-vindo (entra no certificado quando apontar)
      PRONTOS=""; for n in $DP $DP_W; do dns_aqui $n && PRONTOS="$PRONTOS $n"; done; PRONTOS=${PRONTOS# }
      for n in $DP $DP_W; do
        v4=$(ips_v4 $n); v6=$(ips_v6 $n)
        if [[ " $PRONTOS " == *" $n "* ]]; then echo "DNS ok: $n -> $v4"
        else echo "DNS ainda NÃO aponta pra cá: $n -> ${v4:-nenhum endereço}${v6:+ (IPv6: $v6)} | precisa ser: $IP"; fi
      done
      if [[ " $PRONTOS " != *" $DP "* ]]; then
        DP_SITUACAO="pendente: falta o DNS (registro A de $DP e de $DP_W -> $IP; e sem registro AAAA apontando pra fora). O site da Mari segue no endereço de sempre. Depois da troca, rode este mesmo comando de novo."
      else
        # o pedido chega neste nginx? (porta 80 aberta, nada na frente)
        TK=imobily-teste-$(openssl rand -hex 8); echo "$TK" > $DP_ACME/.well-known/acme-challenge/$TK; chmod 644 $DP_ACME/.well-known/acme-challenge/$TK
        CHEGA=1; for n in $PRONTOS; do [ "$(curl -s --max-time 15 http://$n/.well-known/acme-challenge/$TK || true)" = "$TK" ] || { CHEGA=0; echo "AVISO: http://$n não chegou neste nginx (porta 80 fechada? algo na frente do servidor?)"; }; done
        rm -f $DP_ACME/.well-known/acme-challenge/$TK
        if [ "$CHEGA" = 0 ]; then DP_SITUACAO="parado: o DNS aponta, mas o pedido não chega neste nginx; certificado não pedido"
        else
          FALTA_CERT=0; for n in $PRONTOS; do [[ " $(cert_nomes) " == *" $n "* ]] || FALTA_CERT=1; done
          if [ "$FALTA_CERT" = 1 ]; then
            DARGS=""; for n in $PRONTOS; do DARGS="$DARGS -d $n"; done
            echo "pedindo o certificado HTTPS (Let's Encrypt) pra: $PRONTOS"
            if $CERTBOT certonly --webroot -w $DP_ACME --cert-name $DP_CERT $DARGS --non-interactive --agree-tos --register-unsafely-without-email --keep-until-expiring --expand --deploy-hook "systemctl reload nginx"; then
              anota "certificado: $DP_LIVE"
            else
              echo "AVISO: o certbot não emitiu o certificado (o site segue em http no domínio)"
            fi
          else
            echo "certificado já cobre: $(cert_nomes) (mantido)"
          fi
          if [ -z "$(cert_nomes)" ]; then DP_SITUACAO="parado: sem certificado; o domínio abre só em http e o endereço oficial segue o da plataforma"
          elif ! dp_aplicar; then DP_SITUACAO="parado: nginx -t recusou o HTTPS do domínio (voltou o anterior)"
          else
            OK=0; for t in $(seq 1 20); do [ "$(curl -sk -o /dev/null -w '%{http_code}' --resolve $DP:443:127.0.0.1 https://$DP/ || true)" = 200 ] && { OK=1; break; }; sleep 2; done
            if [ "$OK" = 0 ]; then DP_SITUACAO="parado: https://$DP não respondeu 200 por este servidor; o endereço oficial segue o da plataforma"
            elif ! $COMO_IMOBILY "$CARREGA $NODEBIN --no-warnings scripts/dominio.js ativar maricabral '$DP'"; then DP_SITUACAO="parado: o Imobily não marcou o domínio como oficial"
            else
              DP_SITUACAO="no ar: https://$DP (oficial)"
              if [[ " $(cert_nomes) " == *" $DP_W "* ]]; then
                L=$(curl -sk -o /dev/null -w '%{http_code} %{redirect_url}' --resolve $DP_W:443:127.0.0.1 https://$DP_W/ || true)
                echo "conferência: https://$DP -> 200 | https://$DP_W -> $L"
              else
                echo "conferência: https://$DP -> 200 | $DP_W ainda sem certificado (rode de novo quando o DNS dele apontar)"
              fi
            fi
          fi
        fi
      fi
    fi
  fi
  echo "domínio próprio $DP: $DP_SITUACAO"
fi

# ---------------------------------------------------------------- renderizador da Visita 3D (bloco-render.sh)
# Colar no instalar-imobily.sh DEPOIS do passo "serviço systemd" (usa CASA, APP, DADOS, NODEBIN, ENVF, passo, anota).
# Instala UMA vez (marcador) o renderizador em $CASA/render, sem apt e sem tocar em nada do sistema:
#   - Python 3.13 próprio (python-build-standalone, o mesmo que o uv usa) — o do Ubuntu 24.04 é 3.12 e o bpy 5.3.1
#     exige 3.13;
#   - Blender 5.3.1 como módulo Python (bpy, PyPI oficial) num venv, com sha256 fixo de cada pacote;
#   - as bibliotecas de sistema que o bpy e o Chromium headless pedem e o servidor não tem, tiradas dos .deb oficiais
#     do Ubuntu 24.04 (sha256 fixo) e só EXTRAÍDAS em $CASA/render/lib e lib-nav (nada vai pro dpkg, nada no /usr);
#   - sharp + Playwright (npm ci com o lock do projeto: integridade sha512) e o Chrome headless shell;
#   - a unidade systemd imobily-render (Nice 19, CPU/IO ociosos, 1 núcleo, teto de memória, primeiro a morrer).
# Falta de espaço ou falha aqui NÃO para a instalação do Imobily: o bloco avisa e segue sem o renderizador.
# Rodar de novo = não faz nada (marcador). Tudo o que cria vai pra lista "pra desfazer".
passo "renderizador da Visita 3D (Blender/Cycles próprio em $CASA/render)"
RENDER=$CASA/render
RENDER_MARCA="render-1 py3.13.18+20261215 bpy5.3.1 pw1.63.0 shell153.0.8010.12"
RENDER_UNIT=/etc/systemd/system/imobily-render.service
RENDER_MB_PRECISA=3000   # instalado ~1,5 GB + download do bpy (407 MB) aberto ao mesmo tempo + folga pros renders
# Memória: o servidor tem 4 GB e a TechSend mora nele. O render fica com no máximo RENDER_MEM_ALTA de memória real;
# o que passar disso vai pro swap PRÓPRIO do render (arquivo em disco), nunca pra cima da memória dos outros.
RENDER_SWAP=$CASA/render-swap
RENDER_SWAP_MB=4096
RENDER_SWAP_UNIT=/etc/systemd/system/imobily-render-swap.service
RENDER_MEM_ALTA=1400M
RENDER_MEM_TETO=1700M
RENDER_LISTA=$(mktemp)
RENDER_OK=0
if [ -f $RENDER/.instalado ] && [ "$(cat $RENDER/.instalado)" = "$RENDER_MARCA" ]; then
  echo "renderizador já instalado ($RENDER_MARCA): nada a fazer"
  RENDER_OK=1
else
  set +e
  (
    set -euo pipefail
    # a instalação baixa e extrai ~1,5 GB: prioridade mínima de CPU e de disco, pra TechSend não sentir
    renice -n 19 -p $BASHPID >/dev/null 2>&1 || true
    ionice -c3 -p $BASHPID >/dev/null 2>&1 || true
    cria() { echo "$1" >> "$RENDER_LISTA"; }
    [ "$(uname -m)" = x86_64 ] || { echo "AVISO: renderizador só pra x86_64 (este é $(uname -m)): pulado"; exit 3; }
    . /etc/os-release
    [ "${VERSION_ID:-}" = 24.04 ] || { echo "AVISO: as bibliotecas do renderizador são do Ubuntu 24.04 (este é ${VERSION_ID:-?}): pulado"; exit 3; }
    mkdir -p $CASA
    LIVRE=$(df -Pm $CASA | awk 'NR==2{print $4}')
    [ "$LIVRE" -ge $RENDER_MB_PRECISA ] || { echo "AVISO: o renderizador precisa de $RENDER_MB_PRECISA MB livres em $CASA (tem $LIVRE MB): pulado, nada foi instalado"; exit 3; }
    D=$APP/scripts/render-deps
    for f in requirements.txt debs.txt package.json package-lock.json shell.sha256; do [ -f $D/$f ] || { echo "AVISO: falta $D/$f: pulado"; exit 3; }; done
    T=$(mktemp -d /var/tmp/imobily-render.XXXXXX)
    # sem o marcador, $RENDER é só nosso e está incompleto: monta do zero; se qualquer passo falhar, apaga tudo
    trap 'rc=$?; rm -rf "$T"; [ $rc = 0 ] || rm -rf $RENDER' EXIT
    NOVO=$RENDER
    rm -rf $NOVO && mkdir -p $NOVO/lib $NOVO/lib-nav
    # 1) Python 3.13 (python-build-standalone, release 20261215)
    PY=cpython-3.13.18+20261215-x86_64-unknown-linux-gnu-install_only_stripped.tar.gz
    curl -fsSL "https://github.com/astral-sh/python-build-standalone/releases/download/20261215/${PY//+/%2B}" -o $T/py.tgz
    echo "ff74eb4cbfedf13968cb04545b4626bbcd1c05bf976f7dbaa625cb5143ef44b7  $T/py.tgz" | sha256sum -c --quiet -
    mkdir -p $NOVO/python && tar -xzf $T/py.tgz -C $NOVO/python --strip-components=1
    # 2) bpy + dependências, só com o sha256 fixado (pip recusa qualquer outro arquivo)
    $NOVO/python/bin/python3.13 -m venv $NOVO/venv
    TMPDIR=$T $NOVO/venv/bin/pip install -q --no-cache-dir --only-binary=:all: --require-hashes -r $D/requirements.txt
    # 3) bibliotecas dos .deb oficiais do Ubuntu 24.04 (só extraídas; dpkg do sistema não fica sabendo)
    grep -v '^#' $D/debs.txt | while read -r grupo nome versao caminho sha tam; do
      [ -n "$caminho" ] || continue
      deb=$T/$(basename $caminho)
      [ -f $deb ] || curl -fsSL "http://archive.ubuntu.com/ubuntu/$caminho" -o $deb
      echo "$sha  $deb" | sha256sum -c --quiet -
      rm -rf $T/x && mkdir $T/x && dpkg-deb -x $deb $T/x
      dest=$NOVO/lib; [ "$grupo" = navegador ] && dest=$NOVO/lib-nav
      cp -a $T/x/usr/lib/x86_64-linux-gnu/. $dest/
    done
    # 4) sharp + Playwright (lock do projeto) e o Chrome headless shell que o Playwright 1.63 procura
    cp $D/package.json $D/package-lock.json $NOVO/
    (cd $NOVO && PATH=$(dirname $NODEBIN):$PATH npm ci -s --ignore-scripts --no-audit --no-fund)
    curl -fsSL https://cdn.playwright.dev/builds/cft/153.0.8010.12/linux64/chrome-headless-shell-linux64.zip -o $T/shell.zip
    SH=$NOVO/navegador/chromium_headless_shell-1243
    mkdir -p $SH && $NOVO/python/bin/python3.13 -I -m zipfile -e $T/shell.zip $SH/
    [ -d $SH/chrome-headless-shell-linux64 ] || { echo "AVISO: o zip do Chrome headless shell não tem chrome-headless-shell-linux64/"; exit 4; }
    # confere CADA arquivo extraído contra a lista do projeto (o mesmo navegador dos testes) e recusa arquivo a mais
    grep -v '^#' $D/shell.sha256 > $T/shell.sha256
    (cd $SH/chrome-headless-shell-linux64 && sha256sum -c --quiet $T/shell.sha256) \
      || { echo "AVISO: o Chrome headless shell baixado não é o conferido (sha256 diferente): renderizador pulado"; exit 4; }
    (cd $SH/chrome-headless-shell-linux64 && find . -type f ! -name ABOUT | sed 's#^\./##' | sort) > $T/tem.txt
    sed 's#^[0-9a-f]*  ##' $T/shell.sha256 | sort > $T/devia.txt
    cmp -s $T/tem.txt $T/devia.txt || { echo "AVISO: o zip do Chrome headless shell trouxe arquivo fora da lista conferida: renderizador pulado"; exit 4; }
    chmod +x $SH/chrome-headless-shell-linux64/chrome-headless-shell
    : > $SH/INSTALLATION_COMPLETE; : > $SH/DEPENDENCIES_VALIDATED
    # 5) lançador do Blender que o visita-render.js chama (BPY_PYTHON): libs próprias + a ponte de 1 thread/retomada
    cat > $NOVO/bpy-python <<EOF
#!/bin/sh
# lançador do Blender (bpy) do renderizador do Imobily: bibliotecas só daqui, nada do sistema mudado
LD_LIBRARY_PATH=$RENDER/lib exec $RENDER/venv/bin/python $APP/scripts/render-blender.py "\$@"
EOF
    chmod 755 $NOVO/bpy-python
    # 6) prova antes de ligar: o bpy abre e o Chromium sobe com as libs próprias
    LD_LIBRARY_PATH=$NOVO/lib $NOVO/venv/bin/python -c "import bpy; assert bpy.app.version_string.startswith('5.3.1')" >/dev/null 2>&1 \
      || { echo "AVISO: o bpy não abriu com as bibliotecas próprias: renderizador pulado"; exit 4; }
    LD_LIBRARY_PATH=$NOVO/lib-nav $SH/chrome-headless-shell-linux64/chrome-headless-shell --no-sandbox --dump-dom about:blank >/dev/null 2>&1 \
      || { echo "AVISO: o Chrome headless shell não abriu com as bibliotecas próprias: renderizador pulado"; exit 4; }
    chown -R root:root $RENDER && chmod -R go-w $RENDER
    cria $RENDER
    echo "$RENDER_MARCA" > $RENDER/.instalado
    echo "renderizador instalado em $RENDER ($(du -sm $RENDER | cut -f1) MB)"
  )
  RC=$?
  set -e
  [ $RC = 0 ] && RENDER_OK=1 || echo "(o Imobily segue sem o renderizador; nada do sistema foi mudado)"
fi
# swap próprio do render: arquivo de $RENDER_SWAP_MB MB, ligado por uma unidade nossa (nada no /etc/fstab).
# Sem swap o render não sobe (ele não cabe na memória livre junto com a TechSend).
if [ "$RENDER_OK" = 1 ]; then
  set +e
  (
    set -euo pipefail
    if [ ! -f $RENDER_SWAP ]; then
      LIVRE=$(df -Pm $CASA | awk 'NR==2{print $4}')
      [ "$LIVRE" -ge $((RENDER_SWAP_MB + 2048)) ] || { echo "AVISO: sem espaço pro swap do render ($LIVRE MB livres): renderizador desligado"; exit 3; }
      trap 'rc=$?; [ $rc = 0 ] || rm -f $RENDER_SWAP' EXIT
      ( umask 077; : > $RENDER_SWAP )
      fallocate -l ${RENDER_SWAP_MB}M $RENDER_SWAP 2>/dev/null || dd if=/dev/zero of=$RENDER_SWAP bs=1M count=$RENDER_SWAP_MB status=none
      chown root:root $RENDER_SWAP && chmod 600 $RENDER_SWAP
      mkswap -q $RENDER_SWAP >/dev/null
      echo $RENDER_SWAP >> "$RENDER_LISTA"
    fi
    SWAP_TXT="[Unit]
Description=Imobily - swap do renderizador da Visita 3D ($RENDER_SWAP)
ConditionPathExists=$RENDER_SWAP

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/swapon $RENDER_SWAP
ExecStop=/usr/sbin/swapoff $RENDER_SWAP

[Install]
WantedBy=multi-user.target"
    if [ ! -f $RENDER_SWAP_UNIT ] || [ "$(cat $RENDER_SWAP_UNIT)" != "$SWAP_TXT" ]; then
      [ -f $RENDER_SWAP_UNIT ] || echo $RENDER_SWAP_UNIT >> "$RENDER_LISTA"
      printf '%s\n' "$SWAP_TXT" > $RENDER_SWAP_UNIT
      systemctl daemon-reload
      systemctl enable -q imobily-render-swap && echo "imobily-render-swap (habilitado)" >> "$RENDER_LISTA"
    fi
    grep -q "^$RENDER_SWAP " /proc/swaps || systemctl start imobily-render-swap 2>/dev/null || true
    grep -q "^$RENDER_SWAP " /proc/swaps || { echo "AVISO: o swap do render não ligou (sistema de arquivos sem suporte?): renderizador desligado"; exit 4; }
    echo "swap do render ligado ($RENDER_SWAP, $RENDER_SWAP_MB MB)"
  )
  RC=$?
  set -e
  if [ $RC != 0 ]; then
    RENDER_OK=0
    systemctl disable -q --now imobily-render 2>/dev/null || true
    if ! grep -q "^$RENDER_SWAP " /proc/swaps; then   # swap não ligou: não deixa arquivo nem unidade pra trás
      systemctl disable -q imobily-render-swap 2>/dev/null || true
      rm -f $RENDER_SWAP_UNIT $RENDER_SWAP
      systemctl daemon-reload
      grep -v -e "^$RENDER_SWAP" -e "^$RENDER_SWAP_UNIT" -e '^imobily-render-swap ' "$RENDER_LISTA" > "$RENDER_LISTA.n" || true
      mv "$RENDER_LISTA.n" "$RENDER_LISTA"
    fi
    echo "(o Imobily segue sem o renderizador)"
  fi
fi
if [ "$RENDER_OK" = 1 ]; then
  # unidade systemd: só (re)grava se mudou — rodar de novo não mexe em nada
  RENDER_TXT=$(cat <<EOF
[Unit]
Description=Imobily - renderizador da Visita 3D (fila; por padrao so de madrugada)
After=network.target imobily.service imobily-render-swap.service
Requires=imobily-render-swap.service

[Service]
Type=simple
User=imobily
Group=imobily
WorkingDirectory=$APP
EnvironmentFile=$ENVF
Environment=RENDER_CASA=$RENDER
ExecStart=$NODEBIN scripts/render-servidor.js
Restart=on-failure
RestartSec=60
# convivência: CPU e disco só quando sobram, no máximo 1 núcleo, primeiro a morrer se faltar.
# Memória real até $RENDER_MEM_ALTA; o excesso vai pro swap do render (até 3500M), teto duro $RENDER_MEM_TETO.
Nice=19
CPUSchedulingPolicy=idle
IOSchedulingClass=idle
CPUQuota=100%
MemoryHigh=$RENDER_MEM_ALTA
MemoryMax=$RENDER_MEM_TETO
MemorySwapMax=3500M
OOMScoreAdjust=1000
TasksMax=256
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=$DADOS
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
)
  if [ ! -f $RENDER_UNIT ] || [ "$(cat $RENDER_UNIT)" != "$RENDER_TXT" ]; then
    [ -f $RENDER_UNIT ] || echo $RENDER_UNIT >> "$RENDER_LISTA"
    printf '%s\n' "$RENDER_TXT" > $RENDER_UNIT
    systemctl daemon-reload
    systemctl enable -q imobily-render && echo "imobily-render (habilitado)" >> "$RENDER_LISTA"
    systemctl restart imobily-render
    echo "serviço imobily-render no ar (fila em $DADOS/render; enfileirar: node scripts/render-fila.js <slug> <planta.json>)"
  fi
fi
while read -r x; do [ -n "$x" ] && anota "$x"; done < "$RENDER_LISTA"
rm -f "$RENDER_LISTA"

SUF=""
if [ "$TEM_NGINX" = 1 ]; then [ "$NPORTA" != 80 ] && SUF=":$NPORTA"; else SUF=":$PORTA"; fi
echo
[ -n "${AM_CAMINHO:-}" ] && echo "VISITA 3D DE AMOSTRA: https://maricabral.$DOMINIO$SUF$AM_CAMINHO"
if [ "$CONTAS_OK" = 1 ]; then echo "IMOBILY-OK v$VERSAO"; else echo "IMOBILY-PARCIAL v$VERSAO (faltam as contas: rode de novo com ssh -t)"; fi
if [[ "$DP_SITUACAO" == "no ar:"* ]]; then echo "  site da Mari:   https://$DP/ (oficial; o endereço abaixo redireciona pra ele)"; fi
echo "  site da Mari:   $P://maricabral.$PLAT$SUF/"
if [ -z "$DOMINIO" ] && [ "$TEM_NGINX" = 1 ]; then echo "  (pelo IP):      http://$IP$SUF/"; fi
echo "  painel da Mari: $P://maricabral.$PLAT$SUF/painel"
echo "  super admin:    $P://admin.$PLAT$SUF/super"
# página de venda e demo: https só se o certificado válido cobre o nome (senão http, que é o que funciona)
VP=http; VD=http; HN=",$(nomes_https),"; [[ "$HN" == *",$PLAT,"* ]] && VP=https; [[ "$HN" == *",demo.$PLAT,"* ]] && VD=https
if [ -n "$DOMINIO" ]; then echo "  página de venda: $VP://$PLAT$SUF/ (www.$PLAT redireciona pra ela)"; fi
if [ -n "$DEMO_SITUACAO" ] && [ -n "$DOMINIO" ]; then echo "  demonstração:   $VD://demo.$PLAT$SUF/ (${DEMO_SITUACAO%% |*})"; fi
echo "  backups:        /var/backups/imobily (diário, 7 dias)"
[ -n "$DP" ] && echo "  domínio próprio: $DP_SITUACAO"
echo
echo "Criado/alterado nesta execução (pra desfazer):"
if [ ${#MUDOU[@]} = 0 ]; then echo "  nada novo"; else for x in "${MUDOU[@]}"; do echo "  - $x"; done; fi
echo "Sempre regravados pelo instalador: $ENVF, /etc/systemd/system/imobily.service, $ESTADO, $ATU, /usr/local/sbin/imobily-backup, /etc/cron.d/imobily-backup; código em $ORIGEM e $APP."
