#!/usr/bin/env bash
# instalar-imobily.sh — instala (ou atualiza) o Imobily num Ubuntu 22.04/24.04, como root.
#
#   bash instalar-imobily.sh <versao> <senha-do-pacote> [dominio] [--convivencia] [--importar=site-antigo.com.br]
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

CONV=0; POS=(); IMPORTAR=""
for a in "$@"; do case "$a" in --convivencia) CONV=1;; --importar=*) IMPORTAR="${a#--importar=}";; *) POS+=("$a");; esac; done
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
escrever_env() {
  [ -f $ENVF ] || anota $ENVF
  cat > $ENVF <<EOF
# gerado por instalar-imobily.sh — sem senha aqui
PORT=$PORTA
HOST=$NHOST
PLATAFORMA_DOMINIO=$PLAT
PLATAFORMA_HOST_SUPER=admin.$PLAT
PASTA_DADOS=$DADOS
ATRAS_DE_PROXY=$PROXY
COOKIE_SEGURO=$1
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
  if [ "$CONV" = 1 ]; then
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

# ---------------------------------------------------------------- HTTPS (só com domínio, nginx e certbot já presentes)
if [ -n "$DOMINIO" ] && [ "$SEGURO" = 0 ] && [ "$TEM_NGINX" = 1 ]; then
  passo "HTTPS"
  if ! command -v certbot >/dev/null; then
    echo "AVISO: certbot não existe neste servidor; o Imobily segue em http."
  else
    CP=$(mktemp); cp $NGX $CP
    if certbot --nginx -d admin.$DOMINIO -d maricabral.$DOMINIO --non-interactive --agree-tos --register-unsafely-without-email --redirect; then
      escrever_env 1; systemctl restart imobily; SEGURO=1; anota "certificado: /etc/letsencrypt/live/admin.$DOMINIO"
    else
      echo "AVISO: certbot falhou; o Imobily segue em http."
    fi
    if ! nginx -t -q 2>/dev/null; then
      cp $CP $NGX
      nginx -t -q && systemctl reload nginx || falha "nginx -t falhou depois do certbot; confira /etc/nginx"
      echo "o site do Imobily voltou ao http (nginx ok)"
    fi
    rm -f $CP
  fi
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
  [ "$C" = 200 ] || falha "home da Mari respondeu $C"
  echo "home da Mari: 200"
fi
# importação do site antigo da Mari (opcional: --importar=site). Só contagens na tela; falha aqui não desfaz a instalação.
if [ -n "$IMPORTAR" ] && [ -f $DADOS/instancias/maricabral/imobily.db ]; then
  passo "importando os imóveis de $IMPORTAR (pode levar alguns minutos por causa das fotos)"
  sudo -u imobily bash -c "set -a; . $ENVF; set +a; cd $APP; nice -n 10 $NODEBIN --no-warnings scripts/importar.js maricabral '$IMPORTAR' --publicar" || echo "AVISO: a importação não terminou (o resto da instalação está ok)"
fi

# textos da Mari tirados do site antigo e postagens de exemplo em Novidades. Os dois só preenchem o que está vazio; rodar de novo não muda nada.
if [ -f $DADOS/instancias/maricabral/imobily.db ] && [ ! -f $DADOS/.textos-mari-1 ]; then
  passo "textos e novidades da Mari (uma vez só; depois disso o que ela apagar fica apagado)"
  for s in textos-iniciais novidades-exemplo; do
    if [ -f $APP/scripts/$s.js ]; then sudo -u imobily bash -c "set -a; . $ENVF; set +a; cd $APP; $NODEBIN --no-warnings scripts/$s.js maricabral" || echo "AVISO: $s não terminou (o resto da instalação está ok)"; fi
  done
  [ -f $APP/scripts/textos-iniciais.js ] && touch $DADOS/.textos-mari-1
fi
SUF=""
if [ "$TEM_NGINX" = 1 ]; then [ "$NPORTA" != 80 ] && SUF=":$NPORTA"; else SUF=":$PORTA"; fi
echo
if [ "$CONTAS_OK" = 1 ]; then echo "IMOBILY-OK v$VERSAO"; else echo "IMOBILY-PARCIAL v$VERSAO (faltam as contas: rode de novo com ssh -t)"; fi
echo "  site da Mari:   $P://maricabral.$PLAT$SUF/"
if [ -z "$DOMINIO" ] && [ "$TEM_NGINX" = 1 ]; then echo "  (pelo IP):      http://$IP$SUF/"; fi
echo "  painel da Mari: $P://maricabral.$PLAT$SUF/painel"
echo "  super admin:    $P://admin.$PLAT$SUF/super"
echo "  backups:        /var/backups/imobily (diário, 7 dias)"
echo
echo "Criado/alterado nesta execução (pra desfazer):"
if [ ${#MUDOU[@]} = 0 ]; then echo "  nada novo"; else for x in "${MUDOU[@]}"; do echo "  - $x"; done; fi
echo "Sempre regravados pelo instalador: $ENVF, /etc/systemd/system/imobily.service, $ESTADO, $ATU, /usr/local/sbin/imobily-backup, /etc/cron.d/imobily-backup; código em $ORIGEM e $APP."
