#!/bin/bash

# ============================================================
# FIAP LAB - BIBLIOTECA COMUM
#
# Carregada por todos os scripts:
#
#     source "$BIN_DIR/fiaplab.lib.sh"
#
# Concentra o que antes estava copiado em 6 scripts (e ausente
# em outros 2, ja tendo divergido entre eles):
#
#   - credenciais AWS
#   - descoberta e cache do account id
#   - preparo do /tmp, que o CloudShell apaga entre sessoes
#   - terraform init
#
# Nao usa "set -e": os scripts tratam RC explicitamente.
# ============================================================

FIAPLAB_CFG="$HOME/.fiaplab"

ENV_DIR="$HOME/environment"
CONFIG_DIR="$ENV_DIR/config"
CRED_DIR="$ENV_DIR/credenciais"

TMP_APP_DIR="/tmp/fiap"
TF_CACHE="$TMP_APP_DIR/tf_cache"
TF_PROJECTS="$TMP_APP_DIR/tf_projects"
ANSIBLE_VENV="$TMP_APP_DIR/ansible_venv"

# Inventarios do Ansible ficam fora do clone do repositorio config:
# antes, cada ajustar.sh gravava um inv.hosts dentro da propria pasta
# versionada do projeto.
INVENTORY_DIR="$TMP_APP_DIR/inventory"

INVENTORY_FILE=""

TERRAFORM_VERSION="1.16.0"

# Ansible fixado pelo mesmo motivo do Terraform, e com mais urgencia:
# o venv e recriado a cada sessao (o CloudShell apaga o /tmp), e um
# "pip install ansible" sem pin pega o que estiver no PyPI NAQUELE DIA.
# Medido nesta base: em 05/11 um venv novo vinha com ansible 14.6.0
# (core 2.21.6); em 27/11, com 15.0.0 (core 2.22.0). Ou seja, no meio
# do semestre um aluno recria o venv, ganha um core novo e um playbook
# que funcionava passa a falhar so na maquina dele -- o erro mais caro
# de diagnosticar em sala.
#
# Fixado na versao com que os playbooks do repo config foram medidos e
# ajustados (os tetos de async das tasks de apt saem de medicao, nao de
# palpite). Promover e deliberado: teste com uma turma antes.
#
# Aceita variavel de ambiente para experimentar sem editar arquivo:
#     ANSIBLE_VERSION=15.0.0 ~/cloudshell/bin/config.sh --ansible
ANSIBLE_VERSION="${ANSIBLE_VERSION:-14.6.0}"

AWS_REGION="${AWS_REGION:-us-east-1}"

# Code-server (VM do fiaplab): porta e filtro da tag Name usados
# para o status rapido via AWS CLI no menu.
CODE_SERVER_PORT="${CODE_SERVER_PORT:-8099}"
FIAPLAB_NAME_FILTER="${FIAPLAB_NAME_FILTER:-fiaplab-*}"

# Senha do code-server, exibida no destaque do menu. Espelha o default
# do playbook ansible_code_server_ubuntu.yml (repo config); sobrescreva
# com CODE_SERVER_PASSWORD se mudar la.
CODE_SERVER_PASSWORD="${CODE_SERVER_PASSWORD:-fiap}"

# VS Code no navegador (vscode.dev): o vscode.sh do repo config roda NA
# VM (como o dns.sh) e guarda o nome do tunel em ~/.fiap_vscode_nome.
# O menu so mostra o endereco a partir de um cache local, para nao
# abrir SSH a cada vez que redesenha (ver vscode_sync_cache).
VSCODE_SH_URL="${VSCODE_SH_URL:-https://raw.githubusercontent.com/tonanuvem/config/main/vscode.sh}"

# Comando remoto: imprime o nome do tunel so se o servico estiver
# habilitado (um tunel desativado nao deve aparecer no menu).
VSCODE_REMOTE_NOME='[ -s ~/.fiap_vscode_nome ] && systemctl --user is-enabled code-tunnel.service >/dev/null 2>&1 && tr -d "[:space:]" < ~/.fiap_vscode_nome'

# Cores ANSI para destacar a URL do code-server no menu. So quando
# a saida e um terminal (tty); em pipe/arquivo ficam vazias.
if [ -t 1 ]; then
    C_OFF=$'\033[0m'
    C_DIM=$'\033[2m'
    C_BOLD=$'\033[1m'
    C_URL=$'\033[1;96m'      # ciano brilhante, negrito
    C_BADGE=$'\033[1;42;97m' # branco negrito sobre fundo verde
else
    C_OFF=""
    C_DIM=""
    C_BOLD=""
    C_URL=""
    C_BADGE=""
fi

# Desliga a verificacao de host key do Ansible. Exportado no nivel
# do modulo (nao dentro de uma funcao) para valer em qualquer script
# que carregue a lib -- e ser herdado pelo ajustar.sh, que roda o
# ansible-playbook mas nao carrega a lib.
#
# Sem isso, as VMs do lab (recriadas com frequencia, reaproveitando
# IPs publicos) deixam chaves antigas no ~/.ssh/known_hosts e o
# Ansible aborta com "Host key verification failed". VM de lab e
# efemera, entao nao ha o que proteger com host key checking.
export ANSIBLE_HOST_KEY_CHECKING=False

ACCOUNT_ID=""
BUCKET_NAME=""


# ============================================================
# CACHE PERSISTENTE  (~/.fiaplab)
#
# O $HOME sobrevive entre sessoes do CloudShell; o /tmp nao.
# Guardamos aqui o que e caro ou impossivel de redescobrir com
# a credencial vencida -- em especial o account id, do qual o
# nome do bucket de state e derivado.
# ============================================================

cfg_get() {

    [ -f "$FIAPLAB_CFG" ] || return 1

    sed -n "s/^$1=//p" "$FIAPLAB_CFG" | tail -1
}

cfg_set() {

    local TMP

    touch "$FIAPLAB_CFG" 2>/dev/null || return 1

    # Reescrita atomica em vez de "sed -i": evita a diferenca de
    # sintaxe entre GNU e BSD e nao deixa o arquivo truncado se a
    # sessao cair no meio da escrita.
    TMP=$(mktemp) || return 1

    grep -v "^$1=" "$FIAPLAB_CFG" > "$TMP" 2>/dev/null

    printf '%s=%s\n' "$1" "$2" >> "$TMP"

    mv "$TMP" "$FIAPLAB_CFG" || return 1

    chmod 600 "$FIAPLAB_CFG" 2>/dev/null

    return 0
}


# ============================================================
# REPOSITORIOS DO LAB
#
# Sao dois, e os dois mudam durante o semestre:
#
#   cloudshell  este repo (bin/, a lib) -- clonado onde o aluno
#               escolheu, normalmente ~/cloudshell
#   config      ~/environment/config: os .tf dos projetos, os
#               playbooks e o ajustar.sh de cada projeto
#
# Antes, so o lancador ~/fiaplab.sh (gerado pelo comandos.sh)
# atualizava o cloudshell, e o config era atualizado unicamente
# pelo init.sh -- ou seja, playbook corrigido no config nao
# chegava ao aluno sem rodar o init de novo. E quem roda "./ip"
# direto do bin/, sem o lancador, nao atualizava nada.
#
# repo_pull e best-effort de proposito: com timeout, silencioso e
# --ff-only. Sem rede, com GitHub fora do ar ou com edicoes locais
# no clone, o pull falha sem quebrar o comando que o chamou.
#
# Codigo de retorno:  0 = nada mudou (ou nao deu para atualizar)
#                    10 = o HEAD andou (o chamador pode re-executar)
#
# Desative tudo com FIAPLAB_NO_UPDATE=1.
# ============================================================

repo_pull() {

    local DIR="$1"
    local LABEL="${2:-$(basename "$DIR")}"
    local ANTES DEPOIS

    [ -z "$FIAPLAB_NO_UPDATE" ] || return 0
    [ -d "$DIR/.git" ]          || return 0

    ANTES=$(git -C "$DIR" rev-parse HEAD 2>/dev/null)

    if command -v timeout >/dev/null 2>&1; then
        timeout 15 git -C "$DIR" pull --ff-only --quiet 2>/dev/null
    else
        git -C "$DIR" pull --ff-only --quiet 2>/dev/null
    fi

    DEPOIS=$(git -C "$DIR" rev-parse HEAD 2>/dev/null)

    [ -n "$ANTES" ] && [ -n "$DEPOIS" ] || return 0
    [ "$ANTES" != "$DEPOIS" ]           || return 0

    echo "   ✅ $LABEL atualizado ($(git -C "$DIR" log -1 --format=%h 2>/dev/null))"

    return 10
}


# ============================================================
# repos_update : atualiza os dois repos e, se este andou, re-executa
#
# Uso, no topo do comando e logo apos o source da lib:
#
#     repos_update "$BIN_DIR/ip" "$@"
#
# Ordem importa:
#
#   1. config -- nao e codigo em execucao, atualiza sem risco.
#   2. cloudshell -- o script chamador esta rodando, e o bash le o
#      arquivo em pedacos: reescreve-lo no meio da execucao quebra o
#      resto. Entao, se o HEAD andou, re-executamos o comando ja na
#      versao nova (uma vez so, guardado por FIAPLAB_REEXEC) -- e
#      nesse caso esta funcao NAO retorna.
#
# O lancador no $HOME (gerado pelo comandos.sh) ja atualiza o
# cloudshell antes do exec e avisa com FIAPLAB_REPO_PULLED=1, para
# nao pagarmos o mesmo pull duas vezes.
#
# Desative com FIAPLAB_NO_UPDATE=1.
# ============================================================

repos_update() {

    local CMD="$1"
    shift

    [ -z "$FIAPLAB_NO_UPDATE" ] || return 0
    [ -z "$FIAPLAB_REEXEC" ]    || return 0

    echo ""
    echo ">> Atualizando repositórios do lab..."

    repo_pull "$CONFIG_DIR" "config"

    # Lancador ja puxou este repo: nada a fazer aqui.
    [ -z "$FIAPLAB_REPO_PULLED" ] || return 0

    local REPO_DIR
    REPO_DIR="$(cd "$(dirname "$CMD")/.." 2>/dev/null && pwd)"

    [ -n "$REPO_DIR" ] || return 0

    repo_pull "$REPO_DIR" "cloudshell"

    if [ "$?" -eq 10 ] && [ -x "$CMD" ]; then
        export FIAPLAB_REEXEC=1
        exec "$CMD" "$@"
    fi

    return 0
}


# ============================================================
# reset_known_hosts : evita "Host key verification failed"
#
# As VMs do lab sao recriadas reaproveitando IPs publicos, e o
# ~/.ssh/known_hosts persiste no $HOME. A chave antiga passa a
# conflitar com a nova. O ansible e o conectar.sh ja ignoram o
# known_hosts, mas o loop de scp do ajustar.sh (no config) ainda
# o usa durante o criar/recriar -- entao limpamos por seguranca.
#
# No CloudShell o known_hosts so acumula VMs de lab, entao apagar
# o arquivo inteiro nao tem efeito colateral.
# ============================================================

reset_known_hosts() {
    rm -f "$HOME/.ssh/known_hosts" 2>/dev/null
    return 0
}


# ============================================================
# wait_for_ssh : espera o sshd da VM ficar pronto
#
# O "terraform apply" retorna quando a instancia esta "running"
# (EC2), mas o boot do SO + sshd leva mais 20-60s. Sem esperar, o
# scp/ansible do ajustar.sh falha com "Connection refused" na
# porta 22. Testa a porta 22 via /dev/tcp (sem depender de nc).
# ============================================================

_port_aberta() {
    local IP="$1" PORT="$2"
    if command -v timeout >/dev/null 2>&1; then
        timeout 5 bash -c "exec 3<>/dev/tcp/$IP/$PORT" 2>/dev/null
    else
        (exec 3<>"/dev/tcp/$IP/$PORT") 2>/dev/null
    fi
}

wait_for_ssh() {

    local IP="$1"
    local PORT="${2:-22}"
    local MAX="${3:-40}"     # 40 tentativas x 3s ~ 2 min
    local i=0

    [ -n "$IP" ] || return 1

    printf "   Aguardando SSH em %s " "$IP"

    while [ "$i" -lt "$MAX" ]; do
        if _port_aberta "$IP" "$PORT"; then
            echo " pronto."
            return 0
        fi
        printf "."
        sleep 3
        i=$((i + 1))
    done

    echo " tempo esgotado."
    return 1
}


# ============================================================
# ARQUIVO ESTATICO DE CREDENCIAIS
#
# Le o endpoint de credenciais do CloudShell e materializa o
# par credentials/config.
#
# ATENCAO: este arquivo NAO e a fonte de credenciais do CLI.
# Ele existe por um motivo so -- o conectar.sh e o ajustar.sh
# precisam de um arquivo para copiar via scp para dentro da VM.
# ============================================================

aws_write_credentials_file() {

    [ -n "$AWS_CONTAINER_CREDENTIALS_FULL_URI" ] || return 1
    [ -n "$AWS_CONTAINER_AUTHORIZATION_TOKEN" ]  || return 1

    local CREDS KEY SECRET TOKEN

    CREDS=$(curl -s --max-time 5 \
        -H "Authorization: $AWS_CONTAINER_AUTHORIZATION_TOKEN" \
        "$AWS_CONTAINER_CREDENTIALS_FULL_URI" 2>/dev/null)

    [ -n "$CREDS" ] || return 1

    KEY=$(printf '%s' "$CREDS"    | jq -r '.AccessKeyId // empty'     2>/dev/null)
    SECRET=$(printf '%s' "$CREDS" | jq -r '.SecretAccessKey // empty' 2>/dev/null)
    TOKEN=$(printf '%s' "$CREDS"  | jq -r '.Token // empty'           2>/dev/null)

    [ -n "$KEY" ] || return 1

    mkdir -p "$CRED_DIR" || return 1
    chmod 700 "$CRED_DIR" 2>/dev/null

    (
        umask 077

        printf '[default]\naws_access_key_id = %s\naws_secret_access_key = %s\naws_session_token = %s\n' \
            "$KEY" "$SECRET" "$TOKEN" > "$CRED_DIR/credentials"

        printf '[default]\nregion = %s\noutput = json\n' \
            "$AWS_REGION" > "$CRED_DIR/config"
    )

    return 0
}


# ============================================================
# _sts_ok : STS valido, com retry curto (item 2)
#
# Chamado no topo de quase tudo. No caminho feliz a 1a tentativa
# retorna na hora (custo zero). As tentativas extras (2s entre
# elas) so ocorrem quando o STS falha -- absorvem o aquecimento de
# poucos segundos do endpoint de credenciais logo apos abrir o
# CloudShell. Em credencial realmente vencida, apenas atrasa um
# pouco antes de desistir.
# ============================================================

_sts_ok() {

    local tries="${1:-1}" n=0

    while :; do
        aws sts get-caller-identity >/dev/null 2>&1 && return 0
        n=$((n + 1))
        [ "$n" -ge "$tries" ] && return 1
        sleep 2
    done
}


# ============================================================
# aws_login : garante credencial valida AGORA
#
# O CloudShell expoe um provedor de credenciais que se renova
# sozinho (AWS_CONTAINER_CREDENTIALS_FULL_URI). Os scripts
# antigos (run.sh/credenciais.sh) gravavam ~/.aws/credentials no
# $HOME -- que PERSISTE entre End Lab / Start Lab. Como o arquivo
# compartilhado no caminho PADRAO (~/.aws/credentials) tem
# precedencia sobre o provedor de container, um token vencido la
# "ganha" da credencial fresca e produz ExpiredToken em TODA
# sessao (e no meio de um apply longo).
#
# Um simples "unset AWS_SHARED_CREDENTIALS_FILE" NAO resolve: sem a
# variavel, o SDK volta a ler o ~/.aws/credentials padrao. Por isso
# apontamos a variavel para /dev/null (arquivo compartilhado vazio)
# quando ha provedor de container -- assim o ~/.aws/credentials
# padrao nunca e lido e a cadeia usa o container, que se renova
# sozinho (inclusive no meio do "terraform apply", que herda este
# ambiente).
#
# Ordem adotada aqui:
#
#   1) provedor de container do CloudShell  (renova sozinho)
#   2) arquivo estatico recem-gerado        (fallback)
# ============================================================

aws_login() {

    export AWS_DEFAULT_REGION="$AWS_REGION"
    export AWS_EC2_METADATA_DISABLED=true

    # Sempre materializa um arquivo fresco: e o insumo do scp.
    aws_write_credentials_file

    if [ -f "$CRED_DIR/config" ]; then
        export AWS_CONFIG_FILE="$CRED_DIR/config"
    fi

    # 1) Provedor de container: neutraliza um ~/.aws/credentials
    #    estatico (de versoes antigas) apontando o arquivo
    #    compartilhado para /dev/null -- so "unset" nao basta.
    if [ -n "$AWS_CONTAINER_CREDENTIALS_FULL_URI" ]; then

        export AWS_SHARED_CREDENTIALS_FILE=/dev/null

        if _sts_ok 3; then
            return 0
        fi
    fi

    # 2) Fallback: arquivo estatico (token congelado; sem retry,
    #    pois repetir nao revive um token vencido).
    if [ -f "$CRED_DIR/credentials" ]; then

        export AWS_SHARED_CREDENTIALS_FILE="$CRED_DIR/credentials"

        if _sts_ok 1; then
            return 0
        fi
    fi

    return 1
}


# ============================================================
# aws_require : porta de entrada de toda operacao AWS
#
# Chamado imediatamente antes de cada operacao, nao no boot.
# ============================================================

aws_require() {

    aws_login && return 0

    echo ""
    echo "========================================"
    echo " SESSAO AWS EXPIRADA"
    echo "========================================"
    echo ""
    echo "As credenciais temporarias do laboratorio venceram."
    echo ""
    echo "O que fazer:"
    echo ""
    echo "  1. Volte ao AWS Academy e clique em 'Start Lab'"
    echo "     (aguarde o circulo ficar VERDE)."
    echo ""
    echo "  2. Feche esta aba do CloudShell e abra novamente."
    echo ""
    echo "  3. Execute:  ~/fiaplab.sh"
    echo ""
    echo "Sua infraestrutura na AWS nao foi perdida."
    echo ""

    return 1
}


# ============================================================
# get_account_id : online, com fallback no cache
#
# O nome do bucket de state deriva do account id. Com o cache,
# o menu continua sabendo onde esta o state mesmo com a
# credencial vencida, em vez de morrer no boot.
# ============================================================

get_account_id() {

    local ID

    ID=$(aws sts get-caller-identity \
        --query Account \
        --output text 2>/dev/null)

    if [[ "$ID" =~ ^[0-9]{12}$ ]]; then
        cfg_set ACCOUNT_ID "$ID"
    else
        ID=$(cfg_get ACCOUNT_ID)
    fi

    [[ "$ID" =~ ^[0-9]{12}$ ]] || return 1

    ACCOUNT_ID="$ID"
    BUCKET_NAME="tfstate-cloudshell-${ACCOUNT_ID}"

    cfg_set BUCKET_NAME "$BUCKET_NAME"
    cfg_set AWS_REGION "$AWS_REGION"

    return 0
}


# ============================================================
# AMBIENTE TEMPORARIO
#
# O CloudShell preserva o $HOME (1 GB) e apaga o /tmp entre
# sessoes. Terraform e Ansible ficam no /tmp de proposito, para
# nao consumir a cota do $HOME.
# ============================================================

prepare_tmp_environment() {

    mkdir -p "$TF_CACHE" "$TF_PROJECTS" "$ANSIBLE_VENV" "$INVENTORY_DIR"

    export TF_PLUGIN_CACHE_DIR="$TF_CACHE"

    case ":$PATH:" in
        *":$ANSIBLE_VENV/bin:"*) ;;
        *) export PATH="$ANSIBLE_VENV/bin:$PATH" ;;
    esac

    export ANSIBLE_PYTHON_INTERPRETER=auto_silent
    export ANSIBLE_DEPRECATION_WARNINGS=false
    export ANSIBLE_DISPLAY_SKIPPED_HOSTS=false

    printf 'plugin_cache_dir = "%s"\ndisable_checkpoint = true\n' \
        "$TF_CACHE" > "$HOME/.terraformrc"
}


# ============================================================
# LINKS .terraform DOS PROJETOS
# ============================================================

prepare_terraform_projects() {

    [ -d "$CONFIG_DIR" ] || return 0

    local SUBDIR PROJECT TMP_TF_DATA

    for SUBDIR in "$CONFIG_DIR"/*; do

        [ -d "$SUBDIR" ] || continue

        find "$SUBDIR" -maxdepth 1 -type f -name "*.tf" |
            grep -q . || continue

        PROJECT=$(basename "$SUBDIR")
        TMP_TF_DATA="$TF_PROJECTS/$PROJECT"

        mkdir -p "$TMP_TF_DATA"

        if [ -d "$SUBDIR/.terraform" ] && [ ! -L "$SUBDIR/.terraform" ]; then
            rm -rf "$SUBDIR/.terraform"
        fi

        if [ ! -L "$SUBDIR/.terraform" ]; then
            ln -s "$TMP_TF_DATA" "$SUBDIR/.terraform"
        fi

    done
}


# ============================================================
# TERRAFORM
# ============================================================

# ensure_terraform [--force]
#
# Sem --force: nao faz nada se JA existe um terraform no PATH -- e o
# que todo script quer, inclusive um terraform de outra versao, que
# funciona igual para o lab.
#
# Com --force: reinstala a TERRAFORM_VERSION desta lib. Tira o binario
# antigo da frente primeiro, senao "install" escreveria no mesmo lugar
# sem garantia nenhuma quando o terraform do PATH vem de outro
# diretorio (CloudShell com versao pre-instalada). Usado pelo
# config.sh, quando a versao instalada divergiu ou o binario quebrou.
# shellcheck disable=SC2120  # --force vem do config.sh, outro arquivo
ensure_terraform() {

    local FORCE=""
    [ "$1" = "--force" ] && FORCE=1

    if [ -z "$FORCE" ]; then
        command -v terraform >/dev/null 2>&1 && return 0
    else
        local ATUAL
        ATUAL="$(command -v terraform 2>/dev/null)"
        [ -n "$ATUAL" ] && sudo rm -f "$ATUAL" 2>/dev/null
        sudo rm -f /usr/local/bin/terraform 2>/dev/null
        hash -r 2>/dev/null
    fi

    echo ""
    echo ">> Instalando Terraform ${TERRAFORM_VERSION}..."
    echo ""

    local ZIP="terraform_${TERRAFORM_VERSION}_linux_amd64.zip"
    local URL="https://releases.hashicorp.com/terraform/${TERRAFORM_VERSION}/${ZIP}"

    # Subshell: o "cd /tmp" solto que existia aqui mudava o
    # diretorio corrente do fiaplab.sh inteiro.
    (
        cd /tmp || exit 1

        rm -f "$ZIP" terraform

        curl -fsSL -o "$ZIP" "$URL" || exit 1
        unzip -o -q "$ZIP"          || exit 1

        sudo install terraform /usr/local/bin/terraform || exit 1

        rm -f terraform "$ZIP"
    )

    if [ "$?" -ne 0 ]; then
        echo ""
        echo "Nao foi possivel instalar o Terraform ${TERRAFORM_VERSION}."
        echo "Verifique a conexao de rede e tente novamente."
        echo ""
        return 1
    fi

    echo ""
    terraform version | head -1

    return 0
}


# ============================================================
# ANSIBLE
# ============================================================

ensure_ansible() {

    # Aceita o venv que existe, mesmo de outra versao -- igual ao
    # ensure_terraform. Reinstalar 500 MB no meio de um criar.sh por
    # causa de divergencia de versao atrasaria a aula; quem avisa e o
    # diagnostico do config.sh, que compara com ANSIBLE_VERSION e
    # manda recriar (opcao 5) quando interessa.
    if [ -x "$ANSIBLE_VENV/bin/ansible" ] && \
       [ -x "$ANSIBLE_VENV/bin/ansible-playbook" ]; then
        return 0
    fi

    echo ""
    echo ">> Recriando ambiente virtual do Ansible ${ANSIBLE_VERSION}..."
    echo ""

    rm -rf "$ANSIBLE_VENV"

    python3 -m venv "$ANSIBLE_VENV" || {
        echo "Nao foi possivel criar o ambiente virtual."
        return 1
    }

    # Versao fixada (ANSIBLE_VERSION), nao a do dia: ver o comentario
    # do pin no topo desta lib.
    "$ANSIBLE_VENV/bin/pip" install --no-cache-dir "ansible==${ANSIBLE_VERSION}" || {
        echo "Nao foi possivel instalar o Ansible ${ANSIBLE_VERSION}."
        return 1
    }

    export PATH="$ANSIBLE_VENV/bin:$PATH"

    return 0
}


# ============================================================
# prepare_tools : reconstroi o /tmp apagado pelo CloudShell
# ============================================================

prepare_tools() {

    prepare_tmp_environment
    ensure_terraform || return 1
    ensure_ansible   || return 1
    prepare_terraform_projects

    return 0
}


# ============================================================
# prepare_tools_tf : versao so-Terraform
#
# Para os scripts que usam Terraform mas nao o Ansible (ligar,
# suspender, conectar, status, destruir). Evita baixar o Ansible
# (~50 MB) num script que nao precisa dele.
# ============================================================

prepare_tools_tf() {

    prepare_tmp_environment
    ensure_terraform || return 1
    prepare_terraform_projects

    return 0
}


# ============================================================
# TERRAFORM INIT
#
# tf_ensure_init resolve o sintoma mais comum do lab: o aluno
# fecha e reabre o CloudShell, o /tmp e apagado, o .terraform
# (symlink para /tmp) fica vazio e as opcoes ligar/suspender/
# conectar/ip passam a falhar com "Backend initialization
# required" ate ele rodar "Criar infraestrutura" de novo.
# ============================================================

# ============================================================
# ensure_state_bucket : garante o bucket de state S3 (idempotente)
#
# Antes so o init.sh criava o bucket. Mas o backend do Terraform
# aponta para ele em toda operacao, entao rodar criar.sh/destruir
# sem ter rodado o init.sh (caso do instrutor) -- ou depois da
# Limpeza geral, que apaga o bucket -- falhava com "S3 bucket ...
# does not exist". Agora o tf_init garante o bucket sozinho.
# ============================================================

ensure_state_bucket() {

    [ -n "$BUCKET_NAME" ] || get_account_id || return 1

    if aws s3api head-bucket --bucket "$BUCKET_NAME" >/dev/null 2>&1; then
        return 0
    fi

    echo ">> Criando bucket de state S3 ($BUCKET_NAME)..."

    if [ "$AWS_REGION" = "us-east-1" ]; then
        aws s3api create-bucket --bucket "$BUCKET_NAME" \
            --region "$AWS_REGION" >/dev/null 2>&1
    else
        aws s3api create-bucket --bucket "$BUCKET_NAME" \
            --region "$AWS_REGION" \
            --create-bucket-configuration LocationConstraint="$AWS_REGION" >/dev/null 2>&1
    fi

    # Aguarda o bucket ficar disponivel (consistencia eventual do S3);
    # tambem cobre a corrida "ja existe / recem-criado".
    local i=0
    while [ "$i" -lt 10 ]; do
        aws s3api head-bucket --bucket "$BUCKET_NAME" >/dev/null 2>&1 && return 0
        sleep 2
        i=$((i + 1))
    done

    echo "❌ Não foi possível criar/confirmar o bucket de state:"
    echo "   $BUCKET_NAME"
    return 1
}


# Key do state no S3 para um projeto/lote. Sem sufixo = lote padrao
# (compatibilidade com o init.sh). Com sufixo = lote proprio, permitindo
# varios lotes coexistirem, cada um com sua VPC/instancias.
tf_state_key() {
    local PROJECT="$1" SUFIXO="$2"
    if [ -n "$SUFIXO" ]; then
        echo "${PROJECT}/${SUFIXO}/terraform.tfstate"
    else
        echo "${PROJECT}/terraform.tfstate"
    fi
}

tf_init() {

    local PROJECT="$1"
    local SUFIXO="$2"
    local TF_DIR="$CONFIG_DIR/$PROJECT"

    [ -n "$BUCKET_NAME" ] || get_account_id || return 1

    # Garante o bucket antes de configurar o backend.
    ensure_state_bucket || return 1

    local -a BC=(
        -backend-config="bucket=$BUCKET_NAME"
        -backend-config="key=$(tf_state_key "$PROJECT" "$SUFIXO")"
        -backend-config="region=$AWS_REGION"
        -backend-config="use_lockfile=true"
    )

    local TMP RC
    TMP=$(mktemp) || {
        terraform -chdir="$TF_DIR" init -reconfigure -input=false "${BC[@]}"
        return $?
    }

    terraform -chdir="$TF_DIR" init -reconfigure -input=false "${BC[@]}" 2>&1 | tee "$TMP"
    RC=${PIPESTATUS[0]}

    # Projeto criado antes com state LOCAL (ex.: pelo iniciar.sh do
    # proprio projeto, sem backend S3): ao configurar o backend, o
    # Terraform quer migrar o state e, com -input=false, aborta pedindo
    # aprovacao. Migra automaticamente para o S3 preservando os
    # recursos existentes (-force-copy pula a confirmacao).
    if [ "$RC" -ne 0 ] && grep -q "state migration" "$TMP"; then
        echo ""
        echo "⚠️ Estado local detectado (projeto criado fora do backend S3)."
        echo ">> Migrando o estado para o S3 (preservando os recursos)..."
        echo ""
        terraform -chdir="$TF_DIR" init -migrate-state -force-copy -input=false "${BC[@]}" 2>&1 | tee "$TMP"
        RC=${PIPESTATUS[0]}
    fi

    rm -f "$TMP"
    return "$RC"
}

tf_ensure_init() {

    local PROJECT="$1"
    local TF_DIR="$CONFIG_DIR/$PROJECT"

    if [ -d "$TF_DIR/.terraform/providers" ] && \
       [ -f "$TF_DIR/.terraform/terraform.tfstate" ]; then
        return 0
    fi

    echo ""
    echo ">> Reconstruindo ambiente Terraform"
    echo "   (o CloudShell apaga o /tmp entre sessoes)..."
    echo ""

    tf_init "$PROJECT" >/dev/null 2>&1 && return 0

    # Repete sem silenciar para o erro real aparecer.
    tf_init "$PROJECT"
}


# ============================================================
# tf_run_unlock : terraform com auto-liberacao de lock preso
#
# No CloudShell as sessoes morrem no meio de um apply/destroy e
# deixam o state lock (backend S3, use_lockfile=true) preso. O
# proximo apply falha com "Error acquiring the state lock" / 412
# PreconditionFailed. Como e um ambiente de um aluno so, um lock
# preso e quase sempre resto de sessao morta, nao concorrencia
# real -- entao liberamos e tentamos de novo uma vez, escondendo
# o erro do aluno.
#
# Uso: tf_run_unlock "$TF_DIR" apply -auto-approve
# ============================================================

tf_run_unlock() {

    local DIR="$1"
    shift

    local TMP RC LOCK_ID
    TMP=$(mktemp) || { terraform -chdir="$DIR" "$@"; return $?; }

    terraform -chdir="$DIR" "$@" 2>&1 | tee "$TMP"
    RC=${PIPESTATUS[0]}

    if [ "$RC" -ne 0 ] && grep -q "Error acquiring the state lock" "$TMP"; then

        # Extrai o UUID do lock (formato 8-4-4-4-12; nao casa com
        # RequestID/HostID, que tem outro formato).
        LOCK_ID=$(grep -oE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' "$TMP" | head -1)

        if [ -n "$LOCK_ID" ]; then
            echo ""
            echo "⚠️ State lock preso (provavelmente de uma sessão anterior encerrada)."
            echo ">> Liberando o lock e tentando novamente..."
            echo ""

            terraform -chdir="$DIR" force-unlock -force "$LOCK_ID"

            terraform -chdir="$DIR" "$@" 2>&1 | tee "$TMP"
            RC=${PIPESTATUS[0]}
        fi
    fi

    rm -f "$TMP"
    return "$RC"
}


# ============================================================
# tf_list_batches : lista os lotes do projeto a partir do S3
#
# Cada lote criado pelo criar-varias.sh com sufixo tem state
# proprio (<projeto>/<sufixo>/terraform.tfstate); o lote padrao
# fica em <projeto>/terraform.tfstate. Imprime um lote por linha
# -- o lote padrao como linha VAZIA -- entao leia sempre com
# "mapfile -t" (um $(...) descartaria a linha vazia).
#
# Esta listagem estava copiada dentro do destruir-varias.sh; o
# ajustar-varias.sh precisa dela tambem, por isso virou funcao.
# ============================================================

tf_list_batches() {

    local PROJECT="$1"
    local KEY S

    [ -n "$BUCKET_NAME" ] || get_account_id || return 1

    while IFS= read -r KEY; do
        case "$KEY" in
            "$PROJECT"/terraform.tfstate)
                echo "" ;;                                  # lote padrao
            "$PROJECT"/*/terraform.tfstate)
                S="${KEY#"$PROJECT"/}"
                echo "${S%/terraform.tfstate}" ;;
            *) continue ;;                                  # .tflock etc
        esac
    done < <(
        aws s3api list-objects-v2 \
            --bucket "$BUCKET_NAME" --prefix "$PROJECT/" \
            --query 'Contents[].Key' --output text 2>/dev/null |
        tr '\t' '\n' | grep -v '^$'
    )
}


# ============================================================
# INSTANCIAS DO STATE
#
# Le os IDs direto do state. Os scripts antigos rodavam
# "terraform refresh" (deprecado) so para listar IDs -- uma ida
# a AWS de varios segundos para obter dados que nao mudam.
# ============================================================

tf_instance_ids() {

    local PROJECT="$1"
    local TF_DIR="$CONFIG_DIR/$PROJECT"

    # "terraform show -json" usa o formato de state representation:
    # cada recurso e {type, name, values:{id,...}}. O caminho antigo
    # .instances[].attributes.id e do arquivo de state cru e nao casa
    # com essa saida -- por isso ligar/suspender viam "nenhuma
    # instancia" mesmo com a VM existindo.
    terraform -chdir="$TF_DIR" show -json 2>/dev/null |
        jq -r '.. | objects | select(.type? == "aws_instance") | .values?.id? // empty' \
        2>/dev/null
}

tf_public_ips() {

    local PROJECT="$1"
    local TF_DIR="$CONFIG_DIR/$PROJECT"

    terraform -chdir="$TF_DIR" output -json 2>/dev/null |
        jq -r '.ip_externo.value? | if type == "string" then . else (.. | strings) end' \
        2>/dev/null
}


# ============================================================
# INSTANCIAS DA CONTA (via AWS CLI)
#
# Uma unica chamada, rapida (~1s) e independente do Terraform e
# do /tmp. Uma linha por instancia nao-terminada, colunas:
#
#     NOME <TAB> ESTADO <TAB> IP_PUBLICO <TAB> TIPO <TAB> ID
#
# Campos ausentes vem como "None".
# ============================================================

ec2_account_instances() {

    aws ec2 describe-instances \
        --filters "Name=instance-state-name,Values=pending,running,stopping,stopped,rebooting" \
        --query 'Reservations[].Instances[].[Tags[?Key==`Name`]|[0].Value,State.Name,PublicIpAddress,InstanceType,InstanceId]' \
        --output text 2>/dev/null
}


# ============================================================
# STATUS DA VM + EC2 LIGADAS NA CONTA
#
# Mostra, pelo NOME (nao pelo id):
#   1. a VM do fiaplab (estado + URL do code-server);
#   2. a lista de EC2 em execucao na conta, para o aluno ter
#      ciencia de recursos ligados/esquecidos (ex.: Cloud9).
#
# Retorna 0 se encontrou a VM do fiaplab, 1 caso contrario.
# ============================================================

# ============================================================
# codeserver_callout : destaque de acesso ao code-server
#
# Badge + instrucao de copiar/colar + URL em destaque + senha.
# Usado pelo menu (show_vm_status) e pelo comando ip, para os dois
# ficarem identicos. Recebe o IP publico da VM.
# ============================================================

codeserver_callout() {

    local IP="$1"

    echo ""
    echo "  ${C_DIM} ABRA O FIAP LAB NO NAVEGADOR ${C_OFF}"
    echo "  ${C_DIM}copie e cole a URL abaixo (o clique não abre no CloudShell):${C_OFF}"
    echo ""
    echo "      ${C_URL}http://${IP}:${CODE_SERVER_PORT}${C_OFF}"
    echo ""
    echo "      senha: ${C_BOLD}${CODE_SERVER_PASSWORD}${C_OFF}"
    echo ""
}


# ============================================================
# VS CODE TUNNEL : cache por VM do nome do tunel
#
# A fonte da verdade e o ~/.fiap_vscode_nome NA VM; aqui fica uma copia
# por nome de VM (fiaplab-1, ...) no ~/.fiaplab, atualizada pela opcao
# do menu e no boot (vscode_sync_cache), so para o cabecalho.
# ============================================================

_vscode_key() {
    printf 'VSCODE_%s' "$(printf '%s' "$1" | tr -c 'A-Za-z0-9_' '_')"
}

vscode_cache_get() { cfg_get "$(_vscode_key "$1")"; }
vscode_cache_set() { cfg_set "$(_vscode_key "$1")" "$2"; }

vscode_link() {
    echo "https://vscode.dev/tunnel/$1/home/${FIAPLAB_SSH_USER:-ubuntu}"
}

# Le o nome do tunel de cada VM em execucao (best-effort, sem prompt).
vscode_sync_cache() {

    local KEY="$ENV_DIR/labsuser.pem" NAME IP N

    [ -f "$KEY" ] || return 0

    while IFS=$'\t' read -r NAME IP; do
        [ -n "$IP" ] && [ "$IP" != "None" ] || continue
        N=$(ssh -o BatchMode=yes -o ConnectTimeout=5 -o LogLevel=error \
                -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
                -i "$KEY" "${FIAPLAB_SSH_USER:-ubuntu}@$IP" \
                "$VSCODE_REMOTE_NOME" 2>/dev/null </dev/null) || N=""
        vscode_cache_set "$NAME" "$N"
    done < <(fiaplab_running_name_ip)

    return 0
}

# ------------------------------------------------------------
# Liberar o tunel antes de destruir a VM
#
# O nome do tunel fica registrado na conta do GitHub do aluno. Destruir
# a VM sem cancelar esse registro deixa o nome preso por cerca de um dia,
# e a VM recriada recebe "nome em uso". Por isso, antes do Terraform
# destruir (destruir.sh, refazer-vm.sh, limpeza geral), cada VM ligada
# para o servico e roda "code tunnel unregister".
#
# Silencioso quando a VM nao tem tunel. VM desligada ou sem resposta:
# so avisa, e nao impede o destroy.
# ------------------------------------------------------------

VSCODE_REMOTE_LIBERAR='command -v code >/dev/null 2>&1 || exit 0
N=$(tr -d "[:space:]" < ~/.fiap_vscode_nome 2>/dev/null)
if [ -z "$N" ] && ! systemctl --user is-enabled code-tunnel.service >/dev/null 2>&1; then exit 0; fi
code tunnel service uninstall >/dev/null 2>&1
if code tunnel unregister >/dev/null 2>&1; then rm -f ~/.fiap_vscode_nome; echo "OK $N"; else echo "FALHOU $N"; fi'

# vscode_liberar NOME IP : libera o tunel de UMA VM (IP vazio = desligada).
vscode_liberar() {

    local NAME="$1" IP="$2" KEY="$ENV_DIR/labsuser.pem" R N
    N=$(vscode_cache_get "$NAME")

    if [ -z "$IP" ] || [ "$IP" = "None" ] || [ ! -f "$KEY" ]; then
        if [ -n "$N" ]; then
            echo "   ⚠️ $NAME está desligada: o túnel $N não foi liberado e o nome"
            echo "      fica reservado por cerca de um dia (na VM nova, o"
            echo "      ~/fiaplab.sh opção 7 sugere outro)."
            vscode_cache_set "$NAME" ""
        fi
        return 0
    fi

    R=$(ssh -o BatchMode=yes -o ConnectTimeout=8 -o LogLevel=error \
            -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
            -i "$KEY" "${FIAPLAB_SSH_USER:-ubuntu}@$IP" \
            "$VSCODE_REMOTE_LIBERAR" 2>/dev/null </dev/null | tail -1)

    case "$R" in
        "OK "*)
            echo "   🔓 $NAME: túnel ${R#OK } do vscode.dev liberado (o nome pode ser reusado)."
            ;;
        "FALHOU"*)
            N="${R#FALHOU }"
            echo "   ⚠️ $NAME: não consegui liberar o túnel ${N:-do vscode.dev}; o nome"
            echo "      fica reservado por cerca de um dia."
            ;;
        "")
            [ -n "$N" ] && echo "   ⚠️ $NAME não respondeu: o túnel $N pode ficar reservado por cerca de um dia."
            ;;
    esac
    vscode_cache_set "$NAME" ""
    return 0
}

# vscode_liberar_ids ID... : libera o tunel de cada instancia (ligada ou nao).
vscode_liberar_ids() {

    [ "$#" -gt 0 ] || return 0
    local NAME IP

    while IFS=$'\t' read -r NAME IP; do
        [ -n "$NAME" ] || continue
        vscode_liberar "$NAME" "$IP"
    done < <(aws ec2 describe-instances --instance-ids "$@" \
                --query 'Reservations[].Instances[].[Tags[?Key==`Name`]|[0].Value,PublicIpAddress]' \
                --output text 2>/dev/null)
    return 0
}

# vscode_liberar_nomes NOME... : idem, achando as VMs pelo nome (tag Name).
vscode_liberar_nomes() {

    [ "$#" -gt 0 ] || return 0
    local IDS
    IDS=$(aws ec2 describe-instances \
            --filters "Name=tag:Name,Values=$(IFS=,; echo "$*")" \
                      "Name=instance-state-name,Values=pending,running,stopping,stopped" \
            --query 'Reservations[].Instances[].InstanceId' --output text 2>/dev/null)
    [ -n "$IDS" ] && [ "$IDS" != "None" ] || return 0
    # shellcheck disable=SC2086
    vscode_liberar_ids $IDS
}

# vscode_liberar_com_titulo CMD... : roda um dos vscode_liberar* e so
# imprime (com titulo) se houve algo a dizer.
vscode_liberar_com_titulo() {
    local SAIDA
    SAIDA="$("$@")"
    if [ -n "$SAIDA" ]; then
        echo ">> Liberando o túnel do vscode.dev..."
        echo "$SAIDA"
        echo ""
    fi
    return 0
}

# Linha do VS Code no cabecalho, logo abaixo do code-server.
vscode_callout() {

    local N
    N=$(vscode_cache_get "$1")

    if [ -n "$N" ]; then
        echo "  ${C_DIM}ou o VS Code no navegador (entre com o GitHub):${C_OFF}"
        echo ""
        echo "      ${C_URL}$(vscode_link "$N")${C_OFF}"
    else
        echo "  ${C_DIM}A rede bloqueia o IP? Use a opção 7) VS Code no navegador do ~/fiaplab.sh.${C_OFF}"
    fi
    echo ""
}


show_vm_status() {

    local LINHAS NAME STATE IP TYPE ID
    local FIAP=0 RUNNING=0 OUTRAS=0

    LINHAS=$(ec2_account_instances)

    # ---- 1. VM do fiaplab ----
    while IFS=$'\t' read -r NAME STATE IP TYPE ID; do

        [ -z "$ID" ] && continue

        case "$NAME" in
            $FIAPLAB_NAME_FILTER) ;;
            *) continue ;;
        esac

        FIAP=1
        echo "VM          : ${NAME} ($STATE)"

        if [ "$STATE" = "running" ] && [ -n "$IP" ] && [ "$IP" != "None" ]; then
            # Destaque: o aluno precisa ABRIR esta URL no navegador.
            # No CloudShell o clique nao abre o link, entao a URL fica
            # sozinha numa linha, em destaque, para copiar e colar.
            codeserver_callout "$IP"
            vscode_callout "$NAME"
        elif [ "$STATE" = "running" ]; then
            echo "Code-server : aguardando IP público..."
        else
            echo "Code-server : indisponível (VM $STATE) — use a opção 1) Ligar VM"
        fi

    done < <(printf '%s\n' "$LINHAS")

    if [ "$FIAP" = "0" ]; then
        echo "VM          : não encontrada"
        echo "Code-server : indisponível (use a opção 5 → Refazer, ou init.sh)"
    fi

    # ---- 2. EC2 em execucao na conta ----
    echo "----------------------------------------"
    echo "EC2 em execução na conta:"

    while IFS=$'\t' read -r NAME STATE IP TYPE ID; do

        [ -z "$ID" ] && continue
        [ "$STATE" = "running" ] || continue

        RUNNING=$((RUNNING + 1))
        echo "  - ${NAME:-$ID} ($TYPE)"

        case "$NAME" in
            $FIAPLAB_NAME_FILTER) ;;
            *) OUTRAS=$((OUTRAS + 1)) ;;
        esac

    done < <(printf '%s\n' "$LINHAS")

    if [ "$RUNNING" = "0" ]; then
        echo "  (nenhuma)"
    elif [ "$OUTRAS" -gt 0 ]; then
        echo "  ⚠️ Há EC2 ligadas além da VM do lab — suspenda o que não usa."
    fi

    [ "$FIAP" = "1" ]
}


# ============================================================
# INSTANCIAS DO FIAPLAB (via tag) + LIGAR/SUSPENDER
#
# Operam apenas na(s) VM(s) do fiaplab, com mensagens que levam
# em conta o estado atual: nao pedem "numero da VM" e nao mandam
# ligar/suspender o que ja esta no estado desejado.
# ============================================================

# Uma linha por VM do lab nao-terminada:
#
#     ID <TAB> ESTADO <TAB> NOME <TAB> IP_PUBLICO
#
# O IP entrou como 4a coluna para o vm_pick poder mostrar a VM do
# jeito que o aluno a reconhece (nome + IP), sem uma segunda ida a
# AWS. Campos ausentes vem como "None".
fiaplab_instances() {

    aws ec2 describe-instances \
        --filters "Name=tag:Name,Values=${FIAPLAB_NAME_FILTER}" \
                  "Name=instance-state-name,Values=pending,running,stopping,stopped,rebooting" \
        --query 'Reservations[].Instances[].[InstanceId,State.Name,Tags[?Key==`Name`]|[0].Value,PublicIpAddress]' \
        --output text 2>/dev/null |
    sort -t"$(printf '\t')" -k3,3
}

# IPs publicos de TODAS as VMs do fiaplab em execucao (via AWS CLI).
fiaplab_running_ips() {
    aws ec2 describe-instances \
        --filters "Name=tag:Name,Values=${FIAPLAB_NAME_FILTER}" \
                  "Name=instance-state-name,Values=running" \
        --query 'Reservations[].Instances[].PublicIpAddress' \
        --output text 2>/dev/null | tr '\t' '\n' | grep -vE '^(None)?$'
}

# IP da 1a VM do fiaplab em execucao (usado pelo caminho rapido do
# conectar e onde so faz sentido uma VM).
fiaplab_running_ip() {
    fiaplab_running_ips | head -1
}

# "ip<TAB>perfil<TAB>instance-id" de cada VM do fiaplab em execucao.
#
# O perfil e o nome final do ARN do IamInstanceProfile
# ("LabInstanceProfile"), ou "-" quando nao ha perfil anexado. Serve
# para o refresh saber em quais VMs a credencial estatica ainda e
# necessaria e em quais anexar o perfil: lido da AWS, sem SSH.
_ip_profile_awk='$1 != "" && $1 != "None" {
        perfil = $2
        if (perfil == "" || perfil == "None") perfil = "-"
        else sub(/.*\//, "", perfil)
        print $1 "\t" perfil "\t" $3
    }'

fiaplab_running_ip_profile() {
    aws ec2 describe-instances \
        --filters "Name=tag:Name,Values=${FIAPLAB_NAME_FILTER}" \
                  "Name=instance-state-name,Values=running" \
        --query 'Reservations[].Instances[].[PublicIpAddress,IamInstanceProfile.Arn,InstanceId]' \
        --output text 2>/dev/null |
    awk -F'\t' "$_ip_profile_awk"
}

# O mesmo, para UMA instancia achada pelo IP publico (qualquer projeto:
# o conectar.sh tambem entra nos nos do cluster, que nao sao fiaplab-*).
ip_profile_by_ip() {
    aws ec2 describe-instances \
        --filters "Name=ip-address,Values=$1" \
                  "Name=instance-state-name,Values=running" \
        --query 'Reservations[].Instances[].[PublicIpAddress,IamInstanceProfile.Arn,InstanceId]' \
        --output text 2>/dev/null |
    awk -F'\t' "$_ip_profile_awk" | head -1
}

# "nome<TAB>ip" de cada VM do fiaplab em execucao, ordenado por nome
# (fiaplab-1 ... fiaplab-9 -- ordem alfabetica = numerica com 1 digito,
# e a conta do lab tem no maximo 9 instancias).
fiaplab_running_name_ip() {
    aws ec2 describe-instances \
        --filters "Name=tag:Name,Values=${FIAPLAB_NAME_FILTER}" \
                  "Name=instance-state-name,Values=running" \
        --query 'Reservations[].Instances[].[Tags[?Key==`Name`]|[0].Value,PublicIpAddress]' \
        --output text 2>/dev/null | grep -vE '^[[:space:]]*$' | sort -t"$(printf '\t')" -k1,1
}

# vm_start [ID...] / vm_stop [ID...]
#
# Sem argumentos, agem em TODAS as VMs do lab -- o default historico
# e o que a turma quer na maioria das aulas. Com ids, agem so neles:
# e por aqui que o menu passa a escolha do vm_pick quando existe mais
# de uma VM. O estado continua sendo lido da AWS nos dois casos, para
# nao religar o que ja esta ligado nem suspender o que ja parou.
vm_start() {

    local ID STATE NAME IP
    local -a ALVO=()
    local FILTRO=" $* "

    while IFS=$'\t' read -r ID STATE NAME IP; do
        [ -z "$ID" ] && continue
        [ "$#" -eq 0 ] || [[ "$FILTRO" == *" $ID "* ]] || continue
        case "$STATE" in
            running)  echo "✅ ${NAME:-$ID} já está ligada." ;;
            pending)  echo "⏳ ${NAME:-$ID} já está iniciando." ;;
            *)        ALVO+=("$ID") ;;
        esac
    done < <(fiaplab_instances)

    if [ "${#ALVO[@]}" -eq 0 ]; then
        echo ""
        echo "Nada a ligar."
        return 0
    fi

    echo ""
    echo ">> Ligando ${#ALVO[@]} VM(s)..."
    aws ec2 start-instances --instance-ids "${ALVO[@]}" >/dev/null 2>&1 \
        && echo "✅ Comando enviado. Aguarde ~30s e o menu mostrará o IP." \
        || { echo "❌ Erro ao ligar."; return 1; }
}

vm_stop() {

    local ID STATE NAME IP
    local -a ALVO=()
    local FILTRO=" $* "

    while IFS=$'\t' read -r ID STATE NAME IP; do
        [ -z "$ID" ] && continue
        [ "$#" -eq 0 ] || [[ "$FILTRO" == *" $ID "* ]] || continue
        case "$STATE" in
            stopped|stopping) echo "✅ ${NAME:-$ID} já está suspensa." ;;
            *)                ALVO+=("$ID") ;;
        esac
    done < <(fiaplab_instances)

    if [ "${#ALVO[@]}" -eq 0 ]; then
        echo ""
        echo "Nada a suspender."
        return 0
    fi

    echo ""
    echo ">> Suspendendo ${#ALVO[@]} VM(s)..."
    aws ec2 stop-instances --instance-ids "${ALVO[@]}" >/dev/null 2>&1 \
        && echo "✅ Comando enviado." \
        || { echo "❌ Erro ao suspender."; return 1; }
}


# ============================================================
# vm_pick : escolhe em QUAL VM do lab a acao vai agir
#
# O menu nasceu com uma VM so por aluno. Com o criar-varias.sh
# (varios lotes, fiaplab-N-<lote>) as acoes passaram a agir em
# todas -- o que esta certo para ligar/suspender/credenciais -- e
# o Conectar ficou preso no no 1, sem jeito de alcancar as outras.
#
# Regra: com UMA VM nao pergunta nada, exatamente como antes. Com
# duas ou mais, lista e deixa escolher. O menu e a escolha saem no
# stderr e o resultado vem nos arrays globais (mesmo padrao do
# tf_write_inventory/INVENTORY_FILE), para a funcao poder ser
# chamada sem subshell e ainda interagir com o aluno.
#
# Uso:
#     vm_pick "Ligar" all     todas   || return 0
#     vm_pick "Conectar" running ""    || return 0
#     vm_start "${VM_PICK_IDS[@]}"
#
#   <rotulo>  verbo da acao, so para o prompt
#   <estado>  "all" (default) ou "running"
#   <default> "todas" (ENTER = todas) ou "" (exige escolha)
#
# Retorna 0 com VM_PICK_* preenchidos, 1 se cancelou ou nao ha VM.
# ============================================================

VM_PICK_IDS=()
VM_PICK_NAMES=()
VM_PICK_IPS=()

vm_pick() {

    local ROTULO="${1:-Aplicar}"
    local ESTADO="${2:-all}"
    # ${3-todas} (sem os dois-pontos): um "" explicito do chamador tem
    # de valer "sem default", e nao cair no valor padrao -- e o que o
    # conectar.sh usa para exigir a escolha de UMA VM.
    local DEFAULT="${3-todas}"

    local ID STATE NAME IP ESC i
    local -a IDS=() STATES=() NAMES=() IPS=()

    VM_PICK_IDS=()
    VM_PICK_NAMES=()
    VM_PICK_IPS=()

    while IFS=$'\t' read -r ID STATE NAME IP; do
        [ -n "$ID" ] || continue
        [ "$ESTADO" != "running" ] || [ "$STATE" = "running" ] || continue
        IDS+=("$ID")
        STATES+=("$STATE")
        NAMES+=("${NAME:-$ID}")
        IPS+=("$IP")
    done < <(fiaplab_instances)

    # ---- nenhuma ----
    if [ "${#IDS[@]}" -eq 0 ]; then
        if [ "$ESTADO" = "running" ]; then
            echo "❌ Nenhuma VM do lab em execução. Use 1) Ligar VM." >&2
        else
            echo "❌ Nenhuma VM do lab encontrada." >&2
        fi
        return 1
    fi

    # ---- uma so: caminho antigo, sem prompt ----
    if [ "${#IDS[@]}" -eq 1 ]; then
        VM_PICK_IDS=("${IDS[0]}")
        VM_PICK_NAMES=("${NAMES[0]}")
        VM_PICK_IPS=("${IPS[0]}")
        return 0
    fi

    # ---- duas ou mais: pergunta ----
    {
        echo ""
        echo "Há ${#IDS[@]} VMs do lab no ambiente:"
        echo ""

        for i in "${!IDS[@]}"; do
            printf '  %d) %-22s %-9s %s\n' \
                "$((i + 1))" "${NAMES[$i]}" "${STATES[$i]}" \
                "$([ "${IPS[$i]}" = "None" ] && echo "-" || echo "${IPS[$i]}")"
        done

        echo ""
        if [ "$DEFAULT" = "todas" ]; then
            echo "  T) TODAS      C) Cancelar"
        else
            echo "  C) Cancelar"
        fi
        echo ""
    } >&2

    if [ "$DEFAULT" = "todas" ]; then
        read -rp "$ROTULO qual? [T = todas]: " ESC
        [ -n "$ESC" ] || ESC="T"
    else
        read -rp "$ROTULO qual? [1-${#IDS[@]}]: " ESC
    fi

    case "$ESC" in

        [Tt])
            if [ "$DEFAULT" != "todas" ]; then
                echo "❌ Escolha uma VM pelo número." >&2
                return 1
            fi
            VM_PICK_IDS=("${IDS[@]}")
            VM_PICK_NAMES=("${NAMES[@]}")
            VM_PICK_IPS=("${IPS[@]}")
            return 0
            ;;

        [Cc]|"")
            echo "Cancelado." >&2
            return 1
            ;;

        *)
            if [[ "$ESC" =~ ^[0-9]+$ ]] &&
               [ "$ESC" -ge 1 ] && [ "$ESC" -le "${#IDS[@]}" ]; then
                i=$((ESC - 1))
                VM_PICK_IDS=("${IDS[$i]}")
                VM_PICK_NAMES=("${NAMES[$i]}")
                VM_PICK_IPS=("${IPS[$i]}")
                echo "   → ${NAMES[$i]}" >&2
                return 0
            fi
            echo "❌ Opção inválida." >&2
            return 1
            ;;
    esac
}


# ============================================================
# tf_pick_batch : escolhe UM lote do projeto
#
# Mesma regra do vm_pick: com um lote so nao pergunta nada. Serve
# ao Refazer, que precisa de um lote (um state) por vez -- destruir
# varios de uma vez ja e trabalho do destruir-varias.sh.
#
# Define TF_PICK_BATCH (vazio = lote padrao). Retorna 1 se cancelou
# ou se nao ha lote nenhum.
# ============================================================

TF_PICK_BATCH=""

tf_pick_batch() {

    local PROJECT="$1"
    local ESC i
    local -a LOTES=()

    TF_PICK_BATCH=""

    # mapfile: o lote padrao vem do tf_list_batches como linha vazia.
    mapfile -t LOTES < <(tf_list_batches "$PROJECT")

    if [ "${#LOTES[@]}" -eq 0 ]; then
        echo "❌ Nenhum lote encontrado (nenhum state em $PROJECT/ no S3)." >&2
        return 1
    fi

    if [ "${#LOTES[@]}" -eq 1 ]; then
        TF_PICK_BATCH="${LOTES[0]}"
        return 0
    fi

    {
        echo ""
        echo "Há ${#LOTES[@]} lotes do projeto $PROJECT:"
        echo ""
        for i in "${!LOTES[@]}"; do
            echo "  $((i + 1))) ${LOTES[$i]:-(padrão)}"
        done
        echo ""
        echo "  C) Cancelar"
        echo ""
    } >&2

    read -rp "Qual lote? [1-${#LOTES[@]}]: " ESC

    if [[ "$ESC" =~ ^[0-9]+$ ]] &&
       [ "$ESC" -ge 1 ] && [ "$ESC" -le "${#LOTES[@]}" ]; then
        TF_PICK_BATCH="${LOTES[$((ESC - 1))]}"
        echo "   → lote ${TF_PICK_BATCH:-(padrão)}" >&2
        return 0
    fi

    case "$ESC" in
        [Cc]|"") echo "Cancelado." >&2 ;;
        *)       echo "❌ Opção inválida." >&2 ;;
    esac

    return 1
}


# ============================================================
# tf_pick_instance : escolhe UMA instancia do state do lote
#
# Le as instancias do state (ja inicializado no lote desejado) com
# indice, nome e IP, e deixa escolher uma. O indice e o que o
# Terraform entende: "aws_instance.web[2]" para o -replace.
#
# No ubuntu-vm o recurso e "aws_instance.web" com count, e a tag
# Name e "<prefixo>-<index+1>-<lote>" (main.tf do repo config), por
# isso o indice 2 aparece como fiaplab-3-<lote>. O endereco vem do
# proprio state (.address), nao montado a mao, para funcionar tambem
# em projetos com outro nome de recurso.
#
# Define TF_PICK_ADDRESS / TF_PICK_NAME / TF_PICK_IP / TF_PICK_INDEX.
# Retorna 1 se cancelou ou se o state nao tem instancia.
# ============================================================

TF_PICK_ADDRESS=""
TF_PICK_NAME=""
TF_PICK_IP=""
TF_PICK_INDEX=""

tf_pick_instance() {

    local PROJECT="$1"
    local TF_DIR="$CONFIG_DIR/$PROJECT"
    local ESC i IDX NAME IP ADDR
    local -a IDXS=() NAMES=() IPS=() ADDRS=()

    TF_PICK_ADDRESS=""
    TF_PICK_NAME=""
    TF_PICK_IP=""
    TF_PICK_INDEX=""

    while IFS=$'\t' read -r IDX NAME IP ADDR; do
        [ -n "$ADDR" ] || continue
        IDXS+=("$IDX")
        NAMES+=("$NAME")
        IPS+=("$IP")
        ADDRS+=("$ADDR")
    done < <(
        terraform -chdir="$TF_DIR" show -json 2>/dev/null |
        jq -r '.. | objects | select(.type? == "aws_instance") |
               [ (.index // 0),
                 (.values.tags.Name // "?"),
                 (.values.public_ip // "-"),
                 (.address // "aws_instance.\(.name)[\(.index // 0)]") ] | @tsv' \
            2>/dev/null |
        sort -t"$(printf '\t')" -k1,1n
    )

    if [ "${#ADDRS[@]}" -eq 0 ]; then
        echo "❌ Nenhuma instância no state deste lote." >&2
        return 1
    fi

    # Uma instancia so: nada a escolher. Mesma regra do vm_pick e do
    # tf_pick_batch -- perguntar "[1-1]" e atrito, e no lote de uma VM
    # (o do init.sh) esse e o caminho normal do "Refazer 1 VM".
    if [ "${#ADDRS[@]}" -eq 1 ]; then
        TF_PICK_ADDRESS="${ADDRS[0]}"
        TF_PICK_NAME="${NAMES[0]}"
        TF_PICK_IP="${IPS[0]}"
        TF_PICK_INDEX="${IDXS[0]}"
        return 0
    fi

    {
        echo ""
        echo "VMs deste lote (${#ADDRS[@]}):"
        echo ""
        for i in "${!ADDRS[@]}"; do
            printf '  %d) %-22s %-16s %s\n' \
                "$((i + 1))" "${NAMES[$i]}" "${IPS[$i]}" "${ADDRS[$i]}"
        done
        echo ""
        echo "  C) Cancelar"
        echo ""
    } >&2

    read -rp "Refazer qual VM? [1-${#ADDRS[@]}]: " ESC

    if [[ "$ESC" =~ ^[0-9]+$ ]] &&
       [ "$ESC" -ge 1 ] && [ "$ESC" -le "${#ADDRS[@]}" ]; then
        i=$((ESC - 1))
        TF_PICK_ADDRESS="${ADDRS[$i]}"
        TF_PICK_NAME="${NAMES[$i]}"
        TF_PICK_IP="${IPS[$i]}"
        TF_PICK_INDEX="${IDXS[$i]}"
        return 0
    fi

    case "$ESC" in
        [Cc]|"") echo "Cancelado." >&2 ;;
        *)       echo "❌ Opção inválida." >&2 ;;
    esac

    return 1
}


# ============================================================
# lote_prepara : deixa o Terraform pronto para operar NUM lote
#
# Faz o init no state do lote e exporta as variaveis que todo apply
# de lote precisa, porque esquecer uma delas estraga o lote inteiro:
#
#   TF_VAR_ec2_name    sem ela o apply usa o default ("aluno") e
#                      RENOMEIA as VMs do lote de carona
#   TF_VAR_quantidade   sem ela o apply usa o default (1) e DESTROI
#                      as outras VMs do lote
#
# Define LOTE_QTD com quantas instancias o state tem hoje.
# Retorna 1 quando o init falha ou o state esta vazio.
#
# Usado pelos comandos que mexem em um lote existente (porte,
# quantidade, refazer uma VM).
# ============================================================

LOTE_QTD=""

lote_prepara() {

    local PROJECT="$1" SUFIXO="$2"

    LOTE_QTD=""

    if ! tf_init "$PROJECT" "$SUFIXO" >/dev/null 2>&1; then
        echo ""
        echo "❌ Terraform init falhou; repetindo sem silenciar:" >&2
        echo ""
        tf_init "$PROJECT" "$SUFIXO" || return 1
    fi

    if [ -n "$SUFIXO" ]; then
        export TF_VAR_ec2_name="$SUFIXO"
    else
        unset TF_VAR_ec2_name
    fi

    LOTE_QTD=$(tf_instance_ids "$PROJECT" | grep -v '^[[:space:]]*$' | wc -l)

    [[ "$LOTE_QTD" =~ ^[0-9]+$ ]] || { LOTE_QTD=""; return 1; }

    if [ "$LOTE_QTD" -lt 1 ]; then
        echo "❌ O state do lote ${SUFIXO:-(padrão)} não tem nenhuma instância." >&2
        LOTE_QTD=""
        return 1
    fi

    export TF_VAR_quantidade="$LOTE_QTD"

    return 0
}


# ============================================================
# lote_restaura_padrao : devolve o .terraform ao lote padrao
#
# tf_init usa -reconfigure e troca o state key DA PASTA do projeto.
# Sem isto, as opcoes do menu que usam tf_ensure_init (ligar,
# suspender, conectar, ip) passariam a enxergar o ultimo lote
# operado. Chamar sempre antes de sair.
# ============================================================

lote_restaura_padrao() {
    local PROJECT="$1"
    tf_init "$PROJECT" "" >/dev/null 2>&1
    return 0
}


# ============================================================
# tf_lote_tipo : instance_type que o state do lote tem hoje
#
# Le do state, nao do variable.tf: o que vale e o que esta rodando.
# ============================================================

tf_lote_tipo() {

    local PROJECT="$1"
    local TF_DIR="$CONFIG_DIR/$PROJECT"

    terraform -chdir="$TF_DIR" show -json 2>/dev/null |
        jq -r '.. | objects | select(.type? == "aws_instance") |
               .values.instance_type? // empty' 2>/dev/null |
        head -1
}


# ============================================================
# tf_lote_ami / tf_lote_subnet : insumos do dry-run de porte
#
# O "run-instances --dry-run" so responde de verdade com AMI e
# subnet reais -- e e assim que se descobre, de graca, se a conta
# do Academy libera um tipo de instancia fora da familia t2/t3.
# ============================================================

tf_lote_ami() {
    terraform -chdir="$CONFIG_DIR/$1" show -json 2>/dev/null |
        jq -r '.. | objects | select(.type? == "aws_instance") |
               .values.ami? // empty' 2>/dev/null | head -1
}

tf_lote_subnet() {
    terraform -chdir="$CONFIG_DIR/$1" show -json 2>/dev/null |
        jq -r '.. | objects | select(.type? == "aws_instance") |
               .values.subnet_id? // empty' 2>/dev/null | head -1
}


# ============================================================
# ec2_tipo_permitido : o Academy libera este instance_type?
#
# A politica do sandbox normalmente so permite t2/t3; pedir um r5
# volta UnauthorizedOperation no meio do apply, com o lote parado.
# O dry-run descobre antes, sem criar nada e sem custo.
#
# Imprime o motivo e retorna:
#   0 liberado        1 bloqueado pela politica
#   2 indisponivel    3 resposta desconhecida (mostra a saida)
# ============================================================

ec2_tipo_permitido() {

    local TIPO="$1" AMI="$2" SUBNET="$3" SAIDA

    [ -n "$TIPO" ] && [ -n "$AMI" ] || return 3

    local -a ARGS=(
        ec2 run-instances --dry-run
        --image-id "$AMI"
        --instance-type "$TIPO"
        --count 1
    )

    [ -n "$SUBNET" ] && ARGS+=(--subnet-id "$SUBNET")

    SAIDA="$(aws "${ARGS[@]}" 2>&1)"

    case "$SAIDA" in
        *DryRunOperation*)
            echo "   ✅ $TIPO é permitido nesta conta."
            return 0 ;;
        *UnauthorizedOperation*)
            echo "   ❌ $TIPO é bloqueado pela política da conta (AWS Academy)."
            echo "      O sandbox normalmente só libera as famílias t2 e t3."
            return 1 ;;
        *Unsupported*|*InvalidParameterValue*|*InsufficientInstanceCapacity*)
            echo "   ❌ $TIPO não está disponível nesta região/zona."
            return 2 ;;
        *)
            echo "   ⚠️ Resposta inesperada do dry-run:"
            echo "$SAIDA" | sed 's/^/      /' | head -4
            return 3 ;;
    esac
}


# ============================================================
# tf_batch_size : quantas instancias o state do lote tem
#
# O Refazer precisa disto: o criar.sh sem TF_VAR_quantidade cria
# UMA VM, entao refazer um lote de 5 o encolheria para 1 sem avisar.
# ============================================================

tf_batch_size() {

    local PROJECT="$1" SUFIXO="$2" N

    tf_init "$PROJECT" "$SUFIXO" >/dev/null 2>&1 || return 1

    N=$(tf_instance_ids "$PROJECT" | grep -v '^[[:space:]]*$' | wc -l)

    [[ "$N" =~ ^[0-9]+$ ]] || return 1
    [ "$N" -gt 0 ]         || return 1

    echo "$N"
}


# ============================================================
# _cred_file_valida : STS usando SO o arquivo estatico
#
# O provedor nativo do CloudShell tem precedencia sobre o arquivo,
# entao para testar (e depois usar) o token do arquivo e preciso
# desabilitar o provedor nativo nessa chamada.
# ============================================================

_cred_file_valida() {
    local FILE="$1"
    [ -f "$FILE" ] || return 1
    env -u AWS_CONTAINER_CREDENTIALS_FULL_URI \
        -u AWS_CONTAINER_AUTHORIZATION_TOKEN \
        AWS_SHARED_CREDENTIALS_FILE="$FILE" \
        aws sts get-caller-identity >/dev/null 2>&1
}


# ============================================================
# _read_manual_credentials : le um bloco colado pelo usuario
#
# Fallback para quando a sessao do CloudShell venceu: o aluno cola
# o bloco de credenciais do AWS Academy (AWS Details -> AWS CLI).
# Valida por STS antes de aceitar; grava em $CRED_DIR/credentials.
# ============================================================

_read_manual_credentials() {

    local TMP MANUAL

    echo ""
    echo "Cole o bloco de credenciais do AWS Academy"
    echo "(AWS Details → AWS CLI), com as linhas aws_access_key_id,"
    echo "aws_secret_access_key e aws_session_token."
    echo "Ao terminar, dê ENTER e pressione Ctrl-D:"
    echo ""

    MANUAL=$(cat)

    if [ -z "${MANUAL//[[:space:]]/}" ]; then
        echo "❌ Nada foi colado."
        return 1
    fi

    mkdir -p "$CRED_DIR"
    chmod 700 "$CRED_DIR" 2>/dev/null

    TMP=$(mktemp) || return 1

    # Adiciona o cabecalho [default] se o usuario nao colou.
    if printf '%s\n' "$MANUAL" | grep -q '^\['; then
        printf '%s\n' "$MANUAL" > "$TMP"
    else
        { echo "[default]"; printf '%s\n' "$MANUAL"; } > "$TMP"
    fi

    if ! _cred_file_valida "$TMP"; then
        echo ""
        echo "❌ As credenciais coladas não validaram (STS). Nada foi enviado à VM."
        rm -f "$TMP"
        return 1
    fi

    ( umask 077; cp "$TMP" "$CRED_DIR/credentials" )
    rm -f "$TMP"

    # Garante o config (regiao) para a VM.
    if [ ! -f "$CRED_DIR/config" ]; then
        ( umask 077; printf '[default]\nregion = %s\noutput = json\n' "$AWS_REGION" > "$CRED_DIR/config" )
    fi

    echo "✅ Credenciais manuais validadas."
    return 0
}


# ============================================================
# refresh_vm_credentials : reenvia credenciais frescas para a VM
#
# As credenciais copiadas para dentro da VM (~/.aws/credentials) sao
# tokens temporarios que expiram, entao o terraform/aws na VM comeca
# a dar "ExpiredToken". Quem usa o code-server pela web nao passa
# pelo conectar.sh (que ja renova ao conectar por SSH), entao esta
# opcao renova e reenvia sem abrir shell.
#
# Fluxo: tenta renovar automaticamente e VALIDA por STS. Se o token
# automatico estiver expirado (sessao do CloudShell vencida), oferece
# colar as credenciais manualmente (AWS Academy). So envia depois de
# validar, e valida tambem DENTRO da VM ao final.
#
# PREFERE O INSTANCE PROFILE. O ~/.aws/credentials vem ANTES do IMDS
# na cadeia do SDK: um arquivo com chave ali sombreia a LabRole, e
# quando o token vence da ExpiredToken sem cair na role -- e o STS
# passa ate la, entao a copia parecia "validada". Por isso, em cada VM
# (boot do menu, ./ip, opcao 4 e conectar.sh):
#
#   1. sem perfil anexado  -> anexa o LabInstanceProfile (a credencial
#      do Academy pode; medido em 30/11 numa VM criada sem perfil);
#   2. com perfil          -> espera a role no IMDS, tira o arquivo do
#      caminho e confere que o Arn e da role. A credencial da role se
#      renova sozinha;
#   3. se 1 ou 2 falharem  -> copia o arquivo como antes: ficar sem
#      acesso e pior que ter acesso que expira.
#
# FIAPLAB_INSTANCE_PROFILE="" desliga o anexo (passo 1).
# ============================================================

# Saida "so quando ha acao": no ./ip, no boot do menu e no conectar.sh
# (_CRED_QUIETO=1) a VM que ja usa a role sem mudanca nao imprime nada,
# e o cabecalho (_CRED_HDR) so sai antes da primeira linha impressa.
_CRED_HDR=""
_CRED_HDR_FEITO=0
_cred_say() {
    if [ -n "$_CRED_HDR" ] && [ "$_CRED_HDR_FEITO" != 1 ]; then
        echo "$_CRED_HDR"
        _CRED_HDR_FEITO=1
    fi
    echo "$@"
}

# Roda NA VM: espera a role aparecer no IMDS (logo apos o anexo leva
# alguns segundos), tira o arquivo estatico do caminho e valida pelo
# STS. Imprime "OK <role>" (+ " REMOVIDO" se havia arquivo), ou
# "SEMROLE"/"FALHOU" (e devolve o arquivo).
_VM_ROLE_SCRIPT='
R=""
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    T=$(curl -s -m 3 -X PUT http://169.254.169.254/latest/api/token \
        -H "X-aws-ec2-metadata-token-ttl-seconds: 60" 2>/dev/null)
    R=$(curl -s -m 3 -f -H "X-aws-ec2-metadata-token: $T" \
        http://169.254.169.254/latest/meta-data/iam/security-credentials/ 2>/dev/null)
    [ -n "$R" ] && break
    sleep 2
done
[ -n "$R" ] || { echo SEMROLE; exit 0; }
F="$HOME/.aws/credentials"
X=""
[ -f "$F" ] && { mv -f "$F" "$F.fiaplab-bak"; X=" REMOVIDO"; }
if command -v aws >/dev/null 2>&1; then
    A=$(aws sts get-caller-identity --region us-east-1 --query Arn --output text 2>/dev/null)
    case "$A" in
        *":assumed-role/$R/"*) ;;
        *) [ -f "$F.fiaplab-bak" ] && mv -f "$F.fiaplab-bak" "$F"
           echo "FALHOU"; exit 0 ;;
    esac
fi
rm -f "$F.fiaplab-bak"
echo "OK $R$X"
'

# Deixa UMA VM com credencial AWS valida: a role pelo instance profile
# ou, sem ela, o arquivo estatico. PERFIL e ID (de *_ip_profile*) sao
# opcionais: sem eles, procura a instancia pelo IP. A copia espera o
# ambiente apontando para o arquivo estatico (o subshell do refresh).
# Imprime status e retorna 0 (ok), 3 (ok, nada mudou: ja estava na
# role) ou 1 (falha). Com _CRED_QUIETO=1 o caso 3 nao imprime nada.
_push_creds_to_vm() {

    local IP="$1" PERFIL="${2:-}" ID="${3:-}"
    local KEY="$ENV_DIR/labsuser.pem"
    local SSH_OPTS=(-o LogLevel=error -o StrictHostKeyChecking=no \
                    -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 -i "$KEY")
    local U SSH_USER="" REMOTE_HOME R LINHA ANEXOU=0
    local ANEXAR="${FIAPLAB_INSTANCE_PROFILE-LabInstanceProfile}"

    if [ -z "$PERFIL" ]; then
        LINHA="$(ip_profile_by_ip "$IP")"
        PERFIL="$(printf '%s' "$LINHA" | cut -f2)"
        ID="$(printf '%s' "$LINHA" | cut -f3)"
        [ -n "$PERFIL" ] || PERFIL="-"
    fi

    for U in ${FIAPLAB_SSH_USER:-} ubuntu ec2-user; do
        if ssh -o BatchMode=yes "${SSH_OPTS[@]}" "$U@$IP" true 2>/dev/null; then
            SSH_USER="$U"
            break
        fi
    done
    if [ -z "$SSH_USER" ]; then
        _cred_say "   ❌ $IP: não foi possível conectar por SSH."
        return 1
    fi
    REMOTE_HOME="/home/$SSH_USER"

    # 1. Sem perfil: anexa (nao recria a VM nem a reinicia).
    if [ "$PERFIL" = "-" ] && [ -n "$ANEXAR" ] && [ -n "$ID" ] && [ "$ID" != "None" ]; then
        if aws ec2 associate-iam-instance-profile --instance-id "$ID" \
               --iam-instance-profile "Name=$ANEXAR" >/dev/null 2>&1; then
            _cred_say "   🔗 $IP: $ANEXAR anexado à VM."
            PERFIL="$ANEXAR"
            ANEXOU=1
        fi
    fi

    # 2. Com perfil: usa a role e tira o arquivo estatico do caminho.
    if [ "$PERFIL" != "-" ]; then
        R="$(ssh "${SSH_OPTS[@]}" "$SSH_USER@$IP" 'bash -s' <<<"$_VM_ROLE_SCRIPT" 2>/dev/null | tail -1)"
        case "$R" in
            "OK "*)
                set -- $R
                if [ "${3:-}" = "REMOVIDO" ]; then
                    _cred_say "   ✅ $IP ($SSH_USER): credencial temporária removida; passa a usar a $2 do instance profile (renova sozinha)."
                elif [ "$ANEXOU" = 1 ] || [ "${_CRED_QUIETO:-0}" != 1 ]; then
                    _cred_say "   ✅ $IP ($SSH_USER): usa a $2 do instance profile (renova sozinha)."
                fi
                # Ja estava na role e nada mudou: 3 = ok, sem acao.
                [ "${3:-}" = "REMOVIDO" ] || [ "$ANEXOU" = 1 ] || return 3
                return 0
                ;;
        esac
        _cred_say "   ⚠️ $IP: o instance profile não respondeu; usando a credencial temporária."
    fi

    # 3. Sem role: copia o arquivo estatico, como antes.
    ssh "${SSH_OPTS[@]}" "$SSH_USER@$IP" "mkdir -p $REMOTE_HOME/.aws" 2>/dev/null || {
        _cred_say "   ❌ $IP: falha ao preparar a VM."; return 1; }
    scp -q "${SSH_OPTS[@]}" "$CRED_DIR/credentials" \
        "$SSH_USER@$IP:$REMOTE_HOME/.aws/credentials" 2>/dev/null || {
        _cred_say "   ❌ $IP: falha ao copiar credenciais."; return 1; }
    [ -f "$CRED_DIR/config" ] && scp -q "${SSH_OPTS[@]}" "$CRED_DIR/config" \
        "$SSH_USER@$IP:$REMOTE_HOME/.aws/config" 2>/dev/null
    ssh "${SSH_OPTS[@]}" "$SSH_USER@$IP" "chmod 600 $REMOTE_HOME/.aws/credentials" 2>/dev/null

    # Valida na VM so se a AWS CLI existir (o Terraform le o arquivo direto).
    if ssh "${SSH_OPTS[@]}" "$SSH_USER@$IP" "command -v aws >/dev/null 2>&1"; then
        if ssh "${SSH_OPTS[@]}" "$SSH_USER@$IP" "aws sts get-caller-identity >/dev/null 2>&1"; then
            _cred_say "   ✅ $IP ($SSH_USER): credencial temporária copiada e validada (expira com a sessão do lab)."
        else
            _cred_say "   ⚠️ $IP ($SSH_USER): copiado, mas o STS falhou."
            return 1
        fi
    else
        _cred_say "   ✅ $IP ($SSH_USER): copiado (sem AWS CLI; Terraform usa o arquivo)."
    fi
    return 0
}


refresh_vm_credentials() {

    # MODE="auto" (usado no boot): best-effort, sem prompt manual e com
    # saidas curtas -- nao trava/atrapalha a abertura do menu.
    local MODE="$1" RESP
    local KEY="$ENV_DIR/labsuser.pem"

    # 1. Tenta renovar automaticamente (gera/atualiza o arquivo estatico).
    aws_login >/dev/null 2>&1

    # 2. Valida o ARQUIVO que sera enviado (forcando o uso dele).
    if ! _cred_file_valida "$CRED_DIR/credentials"; then
        if [ "$MODE" = "auto" ]; then
            _CRED_HDR=">> Atualizando credenciais da VM..."
            _cred_say "ℹ️ Sessão AWS expirada — use a opção 4 para atualizar as credenciais."
            return 1
        fi
        echo ""
        echo "⚠️ Não foi possível obter um token válido automaticamente"
        echo "   (a sessão do CloudShell provavelmente venceu)."
        echo ""
        read -rp "Colar as credenciais manualmente? (S/n): " RESP
        case "$RESP" in
            [Nn])
                echo ""
                echo "Cancelado. No AWS Academy clique em 'Start Lab' e reabra"
                echo "o CloudShell; ou rode esta opção de novo e escolha colar."
                return 1
                ;;
        esac
        _read_manual_credentials || return 1
    fi

    if [ ! -f "$KEY" ]; then
        echo "❌ Chave SSH não encontrada: $KEY"
        return 1
    fi

    # As credenciais validas estao em $CRED_DIR/credentials. Num subshell,
    # forca o uso do ARQUIVO (o provedor nativo pode estar expirado) sem
    # alterar o ambiente do menu, e envia para TODAS as VMs em execucao.
    (
        export AWS_SHARED_CREDENTIALS_FILE="$CRED_DIR/credentials"
        [ -f "$CRED_DIR/config" ] && export AWS_CONFIG_FILE="$CRED_DIR/config"
        unset AWS_CONTAINER_CREDENTIALS_FULL_URI AWS_CONTAINER_AUTHORIZATION_TOKEN

        # No modo auto (./ip, boot do menu) so aparece o que mudou.
        if [ "$MODE" = "auto" ]; then
            _CRED_HDR=">> Atualizando credenciais da VM..."
            _CRED_QUIETO=1
        fi

        mapfile -t PARES < <(fiaplab_running_ip_profile)

        if [ "${#PARES[@]}" -eq 0 ]; then
            [ "$MODE" = "auto" ] && exit 0
            echo "❌ Nenhuma VM do FIAP LAB está em execução. Use 1) Ligar VM."
            exit 1
        fi

        # Cada VM: role do instance profile (anexando se faltar) ou, sem
        # ela, a copia do arquivo -- ver _push_creds_to_vm.
        OKC=0
        FAILC=0
        for PAR in "${PARES[@]}"; do
            IFS=$'\t' read -r IP PERFIL ID <<<"$PAR"
            _push_creds_to_vm "$IP" "${PERFIL:--}" "$ID"
            case $? in
                0) OKC=$((OKC + 1)) ;;
                3) ;;
                *) FAILC=$((FAILC + 1)) ;;
            esac
        done

        # Nenhuma VM mudou (todas ja na role): nada a dizer no modo auto.
        if [ "$MODE" = "auto" ] && [ "$_CRED_HDR_FEITO" != 1 ]; then
            exit 0
        fi

        if [ "$FAILC" -eq 0 ] && [ "$OKC" -eq 0 ]; then
            echo "✅ Todas as VMs já usam a LabRole do instance profile."
        elif [ "$FAILC" -eq 0 ]; then
            echo "✅ Credenciais atualizadas em $OKC VM(s)."
        else
            echo "⚠️ Atualizado em $OKC VM(s); falhou em $FAILC."
        fi

        [ "$FAILC" -eq 0 ]
    )
    return $?
}


# ============================================================
# IPs PUBLICOS ATUAIS (via AWS CLI, por projeto)
#
# Generico: usa os IDs do state do projeto (rapido, sem refresh)
# e consulta o IP publico ao vivo de cada um, na mesma ordem das
# instancias. Substitui o "terraform apply -refresh-only", que
# era lento e so servia para atualizar o IP no state.
#
# Uma linha por instancia (na ordem); "None" quando a VM esta
# parada e nao tem IP publico.
# ============================================================

ec2_public_ips() {

    local PROJECT="$1"
    local ID
    local IDS

    mapfile -t IDS < <(tf_instance_ids "$PROJECT" | grep -v '^[[:space:]]*$')

    [ "${#IDS[@]}" -gt 0 ] || return 1

    for ID in "${IDS[@]}"; do
        aws ec2 describe-instances \
            --instance-ids "$ID" \
            --query 'Reservations[].Instances[].PublicIpAddress' \
            --output text 2>/dev/null
    done
}


# ============================================================
# INVENTARIO ANSIBLE
#
# Monta o inventario a partir dos IPs do state e grava em
# /tmp/fiap/inventory, nunca dentro do clone do config.
#
# Define INVENTORY_FILE com o caminho gerado.
# ============================================================

tf_write_inventory() {

    local PROJECT="$1"
    local DEST="${2:-$INVENTORY_DIR/${PROJECT}.hosts}"
    local IPS I

    # O grep descarta linhas em branco: sem ele um output vazio
    # geraria um host sem endereco no inventario.
    mapfile -t IPS < <(tf_public_ips "$PROJECT" | grep -v '^[[:space:]]*$')

    if [ "${#IPS[@]}" -eq 0 ]; then
        INVENTORY_FILE=""
        return 1
    fi

    mkdir -p "$(dirname "$DEST")" || return 1

    {
        echo "[nodes]"
        for I in "${!IPS[@]}"; do
            printf 'node%s ansible_ssh_host=%s\n' "$I" "${IPS[$I]}"
        done
    } > "$DEST" || return 1

    INVENTORY_FILE="$DEST"

    return 0
}


# ============================================================
# LIMPEZA GERAL (deep clean) via AWS CLI
#
# Remove recursos criados FORA do Terraform tambem (orfaos): varre
# as regioes do lab, termina todas as EC2, faz o teardown de todas
# as VPCs NAO-default, solta EIPs, e apaga o bucket de state +
# limpa os arquivos locais.
#
# Tudo best-effort: a role do AWS Academy nega alguns deletes e a
# ordem entre recursos varia, entao cada passo ignora falhas e
# segue. NAO toca na VPC default (linha de base da conta).
#
# DESTRUTIVO E IRREVERSIVEL. So faz sentido em conta de laboratorio.
# ============================================================

FIAPLAB_CLEAN_REGIONS="${FIAPLAB_CLEAN_REGIONS:-us-east-1 us-west-2}"

_ec2_terminate_all() {

    local REGION="$1" ID IDS

    IDS=$(aws ec2 describe-instances --region "$REGION" \
        --filters "Name=instance-state-name,Values=pending,running,stopping,stopped" \
        --query 'Reservations[].Instances[].InstanceId' --output text 2>/dev/null)

    [ -n "$IDS" ] || return 0

    for ID in $IDS; do
        echo "     EC2 $ID: liberando proteções e encerrando"
        aws ec2 modify-instance-attribute --region "$REGION" \
            --instance-id "$ID" --no-disable-api-stop 2>/dev/null
        aws ec2 modify-instance-attribute --region "$REGION" \
            --instance-id "$ID" --no-disable-api-termination 2>/dev/null
        aws ec2 terminate-instances --region "$REGION" \
            --instance-ids "$ID" >/dev/null 2>&1
    done

    echo "     aguardando EC2 encerrarem..."
    aws ec2 wait instance-terminated --region "$REGION" --instance-ids $IDS 2>/dev/null
    return 0
}

# Teardown completo de UMA VPC nao-default. Best-effort.
vpc_teardown() {

    local REGION="$1" VPC="$2"
    local elb lis tg nat ep eig acl aid nic att sg dir perms qkey igw sub rt x sgs

    for elb in $(aws elbv2 describe-load-balancers --region "$REGION" \
        --query "LoadBalancers[?VpcId=='$VPC'].LoadBalancerArn" --output text 2>/dev/null); do
        for lis in $(aws elbv2 describe-listeners --region "$REGION" \
            --load-balancer-arn "$elb" --query 'Listeners[].ListenerArn' --output text 2>/dev/null); do
            aws elbv2 delete-listener --region "$REGION" --listener-arn "$lis" 2>/dev/null
        done
        echo "     ELB $elb"
        aws elbv2 delete-load-balancer --region "$REGION" --load-balancer-arn "$elb" 2>/dev/null
    done
    for tg in $(aws elbv2 describe-target-groups --region "$REGION" \
        --query "TargetGroups[?VpcId=='$VPC'].TargetGroupArn" --output text 2>/dev/null); do
        aws elbv2 delete-target-group --region "$REGION" --target-group-arn "$tg" 2>/dev/null
    done

    for nat in $(aws ec2 describe-nat-gateways --region "$REGION" \
        --filter "Name=vpc-id,Values=$VPC" --query 'NatGateways[].NatGatewayId' --output text 2>/dev/null); do
        echo "     NAT $nat"
        aws ec2 delete-nat-gateway --region "$REGION" --nat-gateway-id "$nat" >/dev/null 2>&1
    done
    x=0
    while [ "$x" -lt 40 ]; do
        [ -z "$(aws ec2 describe-nat-gateways --region "$REGION" \
            --filter "Name=vpc-id,Values=$VPC" "Name=state,Values=pending,available,deleting" \
            --query 'NatGateways[].State' --output text 2>/dev/null)" ] && break
        sleep 3; x=$((x + 1))
    done

    for ep in $(aws ec2 describe-vpc-endpoints --region "$REGION" \
        --filters "Name=vpc-id,Values=$VPC" --query 'VpcEndpoints[].VpcEndpointId' --output text 2>/dev/null); do
        aws ec2 delete-vpc-endpoints --region "$REGION" --vpc-endpoint-ids "$ep" >/dev/null 2>&1
    done

    for eig in $(aws ec2 describe-egress-only-internet-gateways --region "$REGION" \
        --query "EgressOnlyInternetGateways[?Attachments[?VpcId=='$VPC']].EgressOnlyInternetGatewayId" --output text 2>/dev/null); do
        aws ec2 delete-egress-only-internet-gateway --region "$REGION" --egress-only-internet-gateway-id "$eig" 2>/dev/null
    done

    for acl in $(aws ec2 describe-network-acls --region "$REGION" \
        --filters "Name=vpc-id,Values=$VPC" "Name=default,Values=false" \
        --query 'NetworkAcls[].NetworkAclId' --output text 2>/dev/null); do
        aws ec2 delete-network-acl --region "$REGION" --network-acl-id "$acl" 2>/dev/null
    done

    for aid in $(aws ec2 describe-network-interfaces --region "$REGION" \
        --filters "Name=vpc-id,Values=$VPC" \
        --query 'NetworkInterfaces[].Association.AssociationId' --output text 2>/dev/null); do
        [ "$aid" = "None" ] && continue
        aws ec2 disassociate-address --region "$REGION" --association-id "$aid" 2>/dev/null
    done

    for nic in $(aws ec2 describe-network-interfaces --region "$REGION" \
        --filters "Name=vpc-id,Values=$VPC" \
        --query 'NetworkInterfaces[].NetworkInterfaceId' --output text 2>/dev/null); do
        att=$(aws ec2 describe-network-interfaces --region "$REGION" \
            --network-interface-ids "$nic" \
            --query 'NetworkInterfaces[].Attachment.AttachmentId' --output text 2>/dev/null)
        if [ -n "$att" ] && [ "$att" != "None" ]; then
            aws ec2 detach-network-interface --region "$REGION" --attachment-id "$att" --force 2>/dev/null
            sleep 3
        fi
        aws ec2 delete-network-interface --region "$REGION" --network-interface-id "$nic" 2>/dev/null
    done

    sgs=$(aws ec2 describe-security-groups --region "$REGION" \
        --filters "Name=vpc-id,Values=$VPC" \
        --query "SecurityGroups[?GroupName!='default'].GroupId" --output text 2>/dev/null)
    for sg in $sgs; do
        for dir in ingress egress; do
            [ "$dir" = ingress ] && qkey='IpPermissions' || qkey='IpPermissionsEgress'
            perms=$(aws ec2 describe-security-groups --region "$REGION" \
                --group-ids "$sg" --query "SecurityGroups[].$qkey" --output json 2>/dev/null)
            { [ -z "$perms" ] || [ "$perms" = '[]' ]; } && continue
            aws ec2 revoke-security-group-"$dir" --region "$REGION" \
                --group-id "$sg" --ip-permissions "$perms" >/dev/null 2>&1
        done
    done
    for sg in $sgs; do
        echo "     SG $sg"
        aws ec2 delete-security-group --region "$REGION" --group-id "$sg" 2>/dev/null
    done

    for igw in $(aws ec2 describe-internet-gateways --region "$REGION" \
        --filters "Name=attachment.vpc-id,Values=$VPC" \
        --query 'InternetGateways[].InternetGatewayId' --output text 2>/dev/null); do
        aws ec2 detach-internet-gateway --region "$REGION" --internet-gateway-id "$igw" --vpc-id "$VPC" 2>/dev/null
        sleep 2
        aws ec2 delete-internet-gateway --region "$REGION" --internet-gateway-id "$igw" 2>/dev/null
    done

    for sub in $(aws ec2 describe-subnets --region "$REGION" \
        --filters "Name=vpc-id,Values=$VPC" --query 'Subnets[].SubnetId' --output text 2>/dev/null); do
        aws ec2 delete-subnet --region "$REGION" --subnet-id "$sub" 2>/dev/null
    done

    for rt in $(aws ec2 describe-route-tables --region "$REGION" \
        --filters "Name=vpc-id,Values=$VPC" \
        --query 'RouteTables[?!(Associations[?Main])].RouteTableId' --output text 2>/dev/null); do
        aws ec2 delete-route-table --region "$REGION" --route-table-id "$rt" 2>/dev/null
    done

    echo "     VPC $VPC"
    aws ec2 delete-vpc --region "$REGION" --vpc-id "$VPC" 2>/dev/null
    return 0
}

_release_eips() {
    local REGION="$1" alloc
    for alloc in $(aws ec2 describe-addresses --region "$REGION" \
        --query 'Addresses[?AssociationId==`null`].AllocationId' --output text 2>/dev/null); do
        [ "$alloc" = "None" ] && continue
        aws ec2 release-address --region "$REGION" --allocation-id "$alloc" 2>/dev/null
    done
}

deep_clean() {

    local REGION VPC d

    aws_require || return 1
    get_account_id 2>/dev/null

    for REGION in $FIAPLAB_CLEAN_REGIONS; do
        echo ""
        echo ">> Região $REGION"
        _ec2_terminate_all "$REGION"
        for VPC in $(aws ec2 describe-vpcs --region "$REGION" \
            --filters "Name=isDefault,Values=false" \
            --query 'Vpcs[].VpcId' --output text 2>/dev/null); do
            echo "   Teardown da VPC $VPC"
            vpc_teardown "$REGION" "$VPC"
        done
        _release_eips "$REGION"

        # Remove a key pair do lab (orfã em contas antigas): se sobrar,
        # o proximo terraform apply falha com InvalidKeyPair.Duplicate.
        # NAO mexe na 'vockey' (fornecida pelo AWS Academy).
        aws ec2 delete-key-pair --region "$REGION" \
            --key-name chave-fiaplab-vm 2>/dev/null
    done

    echo ""
    echo ">> Removendo bucket de state e limpando arquivos locais..."
    if [ -n "$BUCKET_NAME" ]; then
        aws s3 rb "s3://$BUCKET_NAME" --force 2>/dev/null && echo "   bucket $BUCKET_NAME removido"
    fi
    if [ -d "$CONFIG_DIR" ]; then
        for d in "$CONFIG_DIR"/*; do
            [ -L "$d/.terraform" ] && rm -f "$d/.terraform"
            rm -f "$d/backend.tf"
        done
    fi
    rm -rf "$TMP_APP_DIR" 2>/dev/null
    rm -f "$HOME/.fiaplab" "$HOME/.terraformrc" 2>/dev/null
    rm -rf "$CRED_DIR" 2>/dev/null
    rm -f "$CONFIG_DIR/hosts" 2>/dev/null
    reset_known_hosts

    echo ""
    echo "✅ Limpeza geral concluída."
    return 0
}
