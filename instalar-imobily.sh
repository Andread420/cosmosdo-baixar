#!/usr/bin/env bash
# instalar-imobily.sh — instala (ou atualiza) o Imobily numa VPS Ubuntu 22.04/24.04, como root.
#
#   bash instalar-imobily.sh <versao> <senha-do-pacote> [dominio]
#
# Rode com terminal (ssh -t): as senhas do super admin e da Mari são digitadas na tela.
# Rodar de novo atualiza o código sem perder dados (usa scripts/atualizar.sh do projeto).
# Este arquivo não tem segredo nenhum: a senha do pacote vem no comando.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

VERSAO="${1:-}"; SENHA="${2:-}"; DOMINIO_ARG="${3:-}"
BASE="${IMOBILY_BASE:-https://raw.githubusercontent.com/Andread420/cosmosdo-baixar/imobily-pacotes}"
EMAIL_MARI="mjcabral.imobiliaria@hotmail.com"
CASA=/opt/imobily; ORIGEM=$CASA/origem; APP=$CASA/app; DADOS=/var/lib/imobily
ESTADO=/etc/imobily-instalador.conf; ENVF=/etc/imobily.env
NGX=/etc/nginx/sites-available/imobily

passo() { echo; echo "== $*"; }
falha() { echo "ERRO: $*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || falha "rode como root"
[[ "$VERSAO" =~ ^[0-9A-Za-z._-]+$ ]] || falha "uso: bash instalar-imobily.sh <versao> <senha> [dominio]"
[[ "$SENHA" =~ ^[A-Za-z0-9]{16,}$ ]] || falha "senha do pacote inválida (só letras e números)"
if [ -n "$DOMINIO_ARG" ]; then
  [[ "$DOMINIO_ARG" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?\.[a-z]{2,}$ ]] || falha "domínio inválido: $DOMINIO_ARG"
fi
TEM_TTY=0; [ -t 0 ] && [ -t 1 ] && TEM_TTY=1

# ---------------------------------------------------------------- pacotes do sistema
passo "pacotes do sistema"
for t in 1 2 3; do apt-get update -qq && break; echo "apt update falhou (espelho sincronizando?), tentando de novo em 20 s"; sleep 20; done
PACOTES="curl ca-certificates git rsync openssl sudo cron nginx ufw fail2ban certbot python3-certbot-nginx iproute2 xz-utils"
if ! apt-get install -y -qq $PACOTES >/dev/null; then
  echo "(ajustando a instalação do nginx e tentando de novo)"
  # VPS sem IPv6: o site padrão do nginx escuta em [::]:80 e a instalação do nginx falha; tira essa linha e termina
  [ -e /proc/net/if_inet6 ] || sed -i '/listen \[::\]/d' /etc/nginx/sites-available/default
  dpkg --configure -a && apt-get install -y -qq $PACOTES >/dev/null || falha "apt não instalou os pacotes"
fi
V6=""; [ -e /proc/net/if_inet6 ] && V6=1

# ---------------------------------------------------------------- Node 22
node_ok() { command -v node >/dev/null 2>&1 && node -e 'const [a,b]=process.versions.node.split(".").map(Number);process.exit(a===22&&b>=13?0:1)'; }
if ! node_ok; then
  passo "Node 22 (NodeSource)"
  if curl -fsSL https://deb.nodesource.com/setup_22.x -o /tmp/nodesource_setup.sh && bash /tmp/nodesource_setup.sh >/dev/null \
     && apt-get install -y -qq nodejs >/dev/null && node_ok; then :; else
    passo "Node 22 (binário oficial do nodejs.org)"
    case "$(uname -m)" in x86_64) ARQ=x64;; aarch64) ARQ=arm64;; *) falha "arquitetura sem suporte: $(uname -m)";; esac
    T=$(mktemp -d)
    curl -fsSL https://nodejs.org/dist/latest-v22.x/SHASUMS256.txt -o "$T/SHASUMS256.txt"
    NOME=$(grep -oE "node-v22\.[0-9]+\.[0-9]+-linux-$ARQ\.tar\.xz" "$T/SHASUMS256.txt" | head -1)
    [ -n "$NOME" ] || falha "não achei o Node 22 pra $ARQ"
    curl -fsSL "https://nodejs.org/dist/latest-v22.x/$NOME" -o "$T/$NOME"
    (cd "$T" && grep " $NOME\$" SHASUMS256.txt | sha256sum -c -)
    rm -rf /usr/local/lib/nodejs && mkdir -p /usr/local/lib/nodejs
    tar -xJf "$T/$NOME" -C /usr/local/lib/nodejs --strip-components=1
    ln -sf /usr/local/lib/nodejs/bin/node /usr/bin/node
    ln -sf /usr/local/lib/nodejs/bin/npm /usr/bin/npm
    rm -rf "$T"
  fi
fi
node_ok || falha "Node 22.13+ não ficou instalado"
[ -x /usr/bin/node ] || ln -sf "$(command -v node)" /usr/bin/node
echo "node $(node -v)"

# ---------------------------------------------------------------- usuário e pastas
passo "usuário imobily e pastas"
id imobily >/dev/null 2>&1 || useradd --system --create-home --home-dir $CASA --shell /usr/sbin/nologin imobily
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
echo "pacote aberto: Imobily $(node -p "require('$TMP/codigo/package.json').version")"

# ---------------------------------------------------------------- código: repositório local (o atualizar.sh faz git pull dele)
passo "código em $APP"
GIT="sudo -u imobily git -c user.name=instalador -c user.email=instalador@localhost"
[ -d $ORIGEM/.git ] || { mkdir -p $ORIGEM && chown imobily:imobily $ORIGEM && sudo -u imobily git -C $ORIGEM init -q -b main; }
rsync -a --delete --exclude .git "$TMP/codigo/" $ORIGEM/ && chown -R imobily:imobily $ORIGEM
$GIT -C $ORIGEM add -A
if $GIT -C $ORIGEM diff --cached --quiet && $GIT -C $ORIGEM rev-parse -q --verify HEAD >/dev/null; then
  echo "código já está na v$VERSAO"
else
  $GIT -C $ORIGEM commit -q -m "Imobily v$VERSAO"; echo "versão v$VERSAO registrada"
fi
PRIMEIRA=0
[ -d $APP/.git ] || { sudo -u imobily git clone -q $ORIGEM $APP; PRIMEIRA=1; }

# ---------------------------------------------------------------- configuração (/etc/imobily.env)
passo "configuração"
DOMINIO=""
[ -f $ESTADO ] && DOMINIO=$(sed -n 's/^DOMINIO=//p' $ESTADO)
[ -n "$DOMINIO_ARG" ] && DOMINIO="$DOMINIO_ARG"
echo "DOMINIO=$DOMINIO" > $ESTADO
IP=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -1)
[ -n "$IP" ] || IP=$(hostname -I | awk '{print $1}')
if [ -n "$DOMINIO" ]; then PLAT=$DOMINIO; else PLAT="$IP.sslip.io"; fi
SEGURO=0; [ -n "$DOMINIO" ] && [ -d /etc/letsencrypt/live/admin.$DOMINIO ] && SEGURO=1
escrever_env() {
  cat > $ENVF <<EOF
# gerado por instalar-imobily.sh — sem senha aqui
PORT=3000
HOST=127.0.0.1
PLATAFORMA_DOMINIO=$PLAT
PLATAFORMA_HOST_SUPER=admin.$PLAT
PASTA_DADOS=$DADOS
ATRAS_DE_PROXY=1
COOKIE_SEGURO=$1
EOF
  chmod 640 $ENVF && chown root:imobily $ENVF
}
escrever_env $SEGURO
echo "plataforma: $PLAT"

# ---------------------------------------------------------------- serviço systemd
passo "serviço systemd"
cat > /etc/systemd/system/imobily.service <<EOF
[Unit]
Description=Imobily
After=network.target

[Service]
User=imobily
Group=imobily
WorkingDirectory=$APP
EnvironmentFile=$ENVF
ExecStart=/usr/bin/node server.js
Restart=always
RestartSec=3
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=$DADOS
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q imobily

# ---------------------------------------------------------------- testes + atualização de todas as instâncias + reinício
passo "atualizar.sh do projeto (git pull, testes, backup e migração de cada imobiliária, reinício)"
bash $APP/scripts/atualizar.sh

# ---------------------------------------------------------------- nginx
passo "nginx"
MARCA="# imobily-plataforma: $PLAT"
if [ -f $NGX ] && grep -qxF "$MARCA" $NGX; then
  echo "nginx já configurado pra $PLAT (mantido, inclusive o HTTPS do certbot)"
else
  if [ -n "$DOMINIO" ]; then
    NOMES="$DOMINIO *.$DOMINIO"; PADRAO=""; HOSTH='$host'
  else
    # sem domínio: qualquer endereço (inclusive o IP puro) abre a Mari; *.IP.sslip.io abre cada conta e o super admin
    NOMES="*.$PLAT"; PADRAO=" default_server"; HOSTH='$host'
  fi
  cat > $NGX <<EOF
$MARCA
server {
    listen 80;${V6:+
    listen [::]:80;}
    server_name $NOMES;
    client_max_body_size 120m;
    location / {
        proxy_pass http://127.0.0.1:3000;
        proxy_set_header Host $HOSTH;
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_read_timeout 300s;
    }
}
EOF
  if [ -z "$DOMINIO" ]; then
    cat >> $NGX <<EOF
server {
    listen 80$PADRAO;${V6:+
    listen [::]:80$PADRAO;}
    server_name _;
    client_max_body_size 120m;
    location / {
        proxy_pass http://127.0.0.1:3000;
        proxy_set_header Host maricabral.$PLAT;
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_read_timeout 300s;
    }
}
EOF
  fi
  ln -sf $NGX /etc/nginx/sites-enabled/imobily
  rm -f /etc/nginx/sites-enabled/default
fi
nginx -t -q
systemctl enable -q nginx
systemctl reload nginx 2>/dev/null || systemctl restart nginx

# ---------------------------------------------------------------- firewall e fail2ban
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

# ---------------------------------------------------------------- backup diário do data (7 dias)
passo "backup diário"
cat > /usr/local/sbin/imobily-backup <<'EOF'
#!/usr/bin/env bash
# cópia diária de /var/lib/imobily (bancos copiados com VACUUM INTO, sem parar o sistema); guarda 7 dias
set -euo pipefail
DESTINO=/var/backups/imobily; DADOS=/var/lib/imobily
DIA=$(date +%Y-%m-%d); T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
rsync -a --exclude 'backups/' --exclude '*.db' --exclude '*.db-wal' --exclude '*.db-shm' "$DADOS/" "$T/"
cd "$DADOS"
find . -name '*.db' -not -path '*/backups/*' | while read -r f; do
  mkdir -p "$T/$(dirname "$f")"
  node --no-warnings -e 'const {DatabaseSync}=require("node:sqlite");const d=new DatabaseSync(process.argv[1],{readOnly:true});d.prepare("VACUUM INTO ?").run(process.argv[2]);d.close()' "$f" "$T/$f"
done
tar -czf "$DESTINO/imobily-$DIA.tgz" -C "$T" .
chmod 600 "$DESTINO/imobily-$DIA.tgz"
find "$DESTINO" -name 'imobily-*.tgz' -mtime +6 -delete
EOF
chmod 750 /usr/local/sbin/imobily-backup
echo "17 3 * * * root /usr/local/sbin/imobily-backup >> /var/log/imobily-backup.log 2>&1" > /etc/cron.d/imobily-backup
chmod 644 /etc/cron.d/imobily-backup
systemctl enable -q cron && systemctl start cron
/usr/local/sbin/imobily-backup && echo "backup de hoje: $(ls -1 /var/backups/imobily | tail -1) ($(tar -tzf /var/backups/imobily/imobily-$(date +%Y-%m-%d).tgz | grep -c '\.db$') banco(s))"

# ---------------------------------------------------------------- contas: super admin e Mari (senha digitada na tela)
passo "contas"
COMO_IMOBILY="sudo -u imobily bash -c"
CARREGA="set -a; . $ENVF; set +a; cd $APP;"
TEM_SUPER=$($COMO_IMOBILY "$CARREGA node -e 'const {DatabaseSync}=require(\"node:sqlite\");const d=new DatabaseSync(process.env.PASTA_DADOS+\"/central.db\");console.log(d.prepare(\"SELECT count(*) n FROM usuarios WHERE papel=?\").get(\"super\").n)'" 2>/dev/null || echo 0)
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
    while ! [[ "$EMAIL_SUPER" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]]; do read -r -p "E-mail do super admin (login da equipe Disthopic): " EMAIL_SUPER; done
    echo "Senha do SUPER ADMIN (mínimo 10 caracteres):"
    for t in 1 2 3; do $COMO_IMOBILY "$CARREGA node scripts/instalar.js super --email '$EMAIL_SUPER' --nome 'Equipe Disthopic'" && break; [ $t = 3 ] && falha "super admin não criado"; done
  fi
  if [ "$TEM_MARI" = 0 ]; then
    echo "Senha da MARI CABRAL ($EMAIL_MARI, mínimo 8 caracteres):"
    for t in 1 2 3; do $COMO_IMOBILY "$CARREGA node scripts/instalar.js mari --email '$EMAIL_MARI'" && break; [ $t = 3 ] && falha "conta da Mari não criada"; done
  fi
fi

# ---------------------------------------------------------------- HTTPS (só com domínio)
if [ -n "$DOMINIO" ] && [ "$SEGURO" = 0 ] && [ "$TEM_TTY" = 1 ]; then
  passo "HTTPS"
  echo "O DNS de admin.$DOMINIO e maricabral.$DOMINIO já aponta pra $IP?"
  read -r -p "Rodar o certbot agora? (s/N) " R
  if [ "${R:-n}" = s ] || [ "${R:-n}" = S ]; then
    if certbot --nginx -d admin.$DOMINIO -d maricabral.$DOMINIO --redirect; then
      escrever_env 1; systemctl restart imobily; SEGURO=1
    else
      echo "certbot falhou: o site segue em http. Rode este script de novo depois que o DNS apontar."
    fi
  fi
fi

# ---------------------------------------------------------------- conferência final
passo "conferência"
sleep 1
P=http; [ "$SEGURO" = 1 ] && P=https
curl -fsS -o /dev/null -H "Host: admin.$PLAT" http://127.0.0.1/saude || falha "nginx não respondeu"
if [ "$TEM_MARI" = 1 ] || [ -f $DADOS/instancias/maricabral/imobily.db ]; then
  C=$(curl -s -o /dev/null -w '%{http_code}' -H "Host: maricabral.$PLAT" http://127.0.0.1/)
  [ "$C" = 200 ] || falha "home da Mari respondeu $C"
  echo "home da Mari: 200"
fi
echo
if [ "$CONTAS_OK" = 1 ]; then echo "IMOBILY-OK v$VERSAO"; else echo "IMOBILY-PARCIAL v$VERSAO (faltam as contas: rode de novo com ssh -t)"; fi
echo "  site da Mari:  $P://maricabral.$PLAT/"
[ -z "$DOMINIO" ] && echo "  (pelo IP):     http://$IP/"
echo "  painel da Mari: $P://maricabral.$PLAT/painel"
echo "  super admin:   $P://admin.$PLAT/super"
echo "  backups:       /var/backups/imobily (diário, 7 dias)"
