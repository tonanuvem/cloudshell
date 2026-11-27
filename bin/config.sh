#!/bin/bash

# ============================================================
# config.sh - ferramentas do lab (Terraform + Ansible)
#
# As duas ferramentas vivem no /tmp de proposito: o CloudShell
# preserva o $HOME (cota de 1 GB) e apaga o /tmp entre sessoes.
# O virtualenv do Ansible instalado passa de 500 MB (~50 MB de
# download) e o cache de providers do Terraform cresce a cada
# init, entao nenhum dos dois caberia no $HOME. O preco e serem
# reconstruidos a cada sessao -- trabalho do prepare_tools.
#
# Antes nao havia comando proprio para isso: as ferramentas so
# eram preparadas de carona dentro do init.sh, do criar.sh e do
# ansible.sh. Quando uma delas quebrava (pip interrompido, /tmp
# apagado no meio de um apply, terraform de versao divergente),
# nao havia como consertar sem repetir a criacao da infra.
#
# Historico: nasceu como ansible-config.sh, so com o venv do
# Ansible; o Terraform entrou aqui porque o sintoma do aluno e o
# mesmo ("minha ferramenta sumiu") e o conserto tambem.
#
# Uso:
#   config.sh                    menu interativo
#   config.sh --status           diagnostico das duas (nao instala)
#   config.sh --garantir         instala o que faltar (idempotente)
#   config.sh --refazer          reinstala as duas, uma confirmacao
#   config.sh --terraform        reinstala so o Terraform da lib
#   config.sh --ansible          recria so o virtualenv do Ansible
#   config.sh --dump             ansible-config dump --only-changed
#   config.sh --ping [projeto]   ansible -m ping nas VMs do projeto
#   config.sh --ajuda
# ============================================================

# Localiza o proprio diretorio (bin/) para achar a lib e os
# scripts irmaos, sem depender de copias no $HOME.
BIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

source "$BIN_DIR/fiaplab.lib.sh"

# So o /tmp (rapido): define PATH, ANSIBLE_*, TF_PLUGIN_CACHE_DIR e
# cria os diretorios. NAO instala nada -- o --status precisa poder
# dizer "faltando".
prepare_tmp_environment

PROJETO_DEFAULT="$(cfg_get LAST_PROJECT)"
[ -n "$PROJETO_DEFAULT" ] || PROJETO_DEFAULT="ubuntu-vm"


# ============================================================
# Leitura do Terraform instalado
# ============================================================

# Versao numerica do terraform do PATH ("1.16.0"), vazio se nao ha.
tf_versao_instalada() {
    command -v terraform >/dev/null 2>&1 || return 1
    terraform version 2>/dev/null | head -1 | sed -n 's/^Terraform v//p'
}

# Versao do PACOTE ansible no venv ("14.6.0") -- e o que ANSIBLE_VERSION
# fixa. Nao confundir com "ansible --version", que mostra o core
# ("2.21.6"): sao numeracoes diferentes, e o core e o que aparece nos
# erros dos playbooks, entao o diagnostico mostra os dois.
ansible_versao_instalada() {
    [ -x "$ANSIBLE_VENV/bin/python" ] || return 1
    "$ANSIBLE_VENV/bin/python" -m pip show ansible 2>/dev/null |
        sed -n 's/^Version: //p'
}


# ============================================================
# STATUS : diagnostico das duas ferramentas
#
# Retorna 0 so quando as duas estao prontas, para servir de
# verificacao em script ("config.sh --status && ...").
# ============================================================

cfg_status() {

    local TF_BIN TF_VER AN_VER ANSIBLE_OK=0 TF_OK=0
    local SUBDIR PROJETO LINK F

    echo ""
    echo "========================================"
    echo " FERRAMENTAS DO LAB"
    echo "========================================"

    # ---------------- Terraform ----------------

    echo ""
    echo "TERRAFORM"

    TF_BIN="$(command -v terraform 2>/dev/null)"
    TF_VER="$(tf_versao_instalada)"

    if [ -n "$TF_BIN" ]; then

        echo "   binário : $TF_BIN"
        echo "   versão  : ${TF_VER:-desconhecida}   (esperada: $TERRAFORM_VERSION)"

        if [ -n "$TF_VER" ] && [ "$TF_VER" != "$TERRAFORM_VERSION" ]; then
            # Nao e erro: o ensure_terraform aceita qualquer versao ja
            # instalada, e o lab funciona com ela. Mas e a explicacao
            # de "no meu CloudShell deu outro erro", entao aparece.
            echo "   ⚠️ versão diferente da fixada na lib (opção 3 reinstala)"
        fi

        TF_OK=1
        echo "   ✅ pronto"

    else
        echo "   ❌ não instalado"
        echo "      (opção 2 instala a $TERRAFORM_VERSION)"
    fi

    echo "   cache   : $TF_CACHE"
    echo "             TF_PLUGIN_CACHE_DIR=${TF_PLUGIN_CACHE_DIR:-(vazio)}"

    # ---------------- Projetos (.terraform -> /tmp) ----------------
    #
    # Sintoma classico do lab: o CloudShell apaga o /tmp, o link
    # .terraform da pasta do projeto aponta para o vazio e as
    # operacoes falham com "Backend initialization required".

    echo ""
    echo "PROJETOS TERRAFORM"

    if [ -d "$CONFIG_DIR" ]; then

        local ACHOU=0

        for SUBDIR in "$CONFIG_DIR"/*; do

            [ -d "$SUBDIR" ] || continue
            find "$SUBDIR" -maxdepth 1 -type f -name "*.tf" | grep -q . || continue

            ACHOU=1
            PROJETO="$(basename "$SUBDIR")"
            LINK="$SUBDIR/.terraform"

            if [ -d "$LINK/providers" ] && [ -f "$LINK/terraform.tfstate" ]; then
                printf '   %-16s ✅ init feito\n' "$PROJETO"
            elif [ -L "$LINK" ]; then
                printf '   %-16s ⚠️ link ok, sem init (a 1ª operação refaz)\n' "$PROJETO"
            else
                printf '   %-16s ⚠️ sem .terraform (opção 2 recria o link)\n' "$PROJETO"
            fi

        done

        [ "$ACHOU" = "1" ] || echo "   (nenhum projeto com .tf em $CONFIG_DIR)"

    else
        echo "   ❌ $CONFIG_DIR não existe (rode o init.sh)"
    fi

    # ---------------- Ansible ----------------

    echo ""
    echo "ANSIBLE"
    echo "   virtualenv : $ANSIBLE_VENV"

    if [ -d "$ANSIBLE_VENV" ]; then
        echo "   tamanho    : $(du -sh "$ANSIBLE_VENV" 2>/dev/null | cut -f1)"
    else
        echo "   tamanho    : (diretório não existe)"
    fi

    if [ -x "$ANSIBLE_VENV/bin/ansible" ] && \
       [ -x "$ANSIBLE_VENV/bin/ansible-playbook" ]; then

        ANSIBLE_OK=1
        AN_VER="$(ansible_versao_instalada)"

        echo "   pacote     : ${AN_VER:-desconhecido}   (esperado: $ANSIBLE_VERSION)"
        echo "   core       : $("$ANSIBLE_VENV/bin/ansible" --version 2>/dev/null | head -1)"
        echo "   python     : $(python3 --version 2>&1 | head -1)"

        if [ -n "$AN_VER" ] && [ "$AN_VER" != "$ANSIBLE_VERSION" ]; then
            # Venv criado antes do pin, ou com ANSIBLE_VERSION no
            # ambiente. Nao impede nada, mas e a explicacao de
            # "o playbook falha so na minha maquina".
            echo "   ⚠️ versão diferente da fixada na lib (opção 5 recria)"
        fi

        case ":$PATH:" in
            *":$ANSIBLE_VENV/bin:"*) echo "   PATH       : venv no PATH ✅" ;;
            *)                       echo "   PATH       : venv FORA do PATH ❌" ;;
        esac

        echo "   ✅ pronto"
    else
        echo "   ❌ venv incompleto ou ausente"
        echo "      (opção 2 instala; opção 4 recria do zero)"
    fi

    echo "   ANSIBLE_HOST_KEY_CHECKING  = ${ANSIBLE_HOST_KEY_CHECKING:-(vazio)}"
    echo "   ANSIBLE_PYTHON_INTERPRETER = ${ANSIBLE_PYTHON_INTERPRETER:-(vazio)}"

    # ---------------- Lab ----------------

    echo ""
    echo "LAB"

    if [ -f "$ENV_DIR/labsuser.pem" ]; then
        echo "   ✅ chave SSH: $ENV_DIR/labsuser.pem"
    else
        echo "   ❌ chave SSH ausente: $ENV_DIR/labsuser.pem"
        echo "      Baixe a labsuser.pem do AWS Academy para ~/environment."
    fi

    if compgen -G "$INVENTORY_DIR/*.hosts" >/dev/null 2>&1; then
        for F in "$INVENTORY_DIR"/*.hosts; do
            printf '   inventário : %-28s %s host(s)\n' \
                "$(basename "$F")" \
                "$(grep -c 'ansible_ssh_host' "$F" 2>/dev/null)"
        done
    else
        echo "   inventário : nenhum gerado ainda"
    fi

    echo ""

    [ "$TF_OK" = "1" ] && [ "$ANSIBLE_OK" = "1" ] && return 0
    return 1
}


# ============================================================
# GARANTIR : instala o que faltar (idempotente)
#
# prepare_tools = /tmp + Terraform + Ansible + links .terraform.
# E exatamente o que o init.sh/criar.sh fazem antes de operar.
# ============================================================

cfg_garantir() {

    echo ""
    echo ">> Verificando Terraform e Ansible..."

    prepare_tools || {
        echo ""
        echo "❌ Não foi possível preparar as ferramentas."
        echo ""
        echo "   Verifique a conexão de rede do CloudShell e tente de novo."
        echo ""
        return 1
    }

    echo ""
    echo "✅ Terraform: $(terraform version 2>/dev/null | head -1)"
    echo "✅ Ansible  : $("$ANSIBLE_VENV/bin/ansible" --version 2>/dev/null | head -1)"
    echo ""

    return 0
}


# ============================================================
# TERRAFORM : reinstala a versao fixada na lib
#
# O ensure_terraform normal sai na hora se existe QUALQUER
# terraform no PATH, entao reinstalar exige o --force.
# ============================================================

cfg_terraform() {

    local VER_ATUAL CONFIRMA
    # --sim: ja confirmado por quem chamou (o cfg_refazer pergunta uma
    # vez pelas duas, em vez de um prompt por ferramenta).
    local SEM_CONFIRMA=""
    [ "$1" = "--sim" ] && SEM_CONFIRMA=1

    VER_ATUAL="$(tf_versao_instalada)"

    echo ""
    echo "========================================"
    echo " REINSTALAR O TERRAFORM"
    echo "========================================"
    echo ""
    echo "Instalada : ${VER_ATUAL:-(nenhuma)}"
    echo "Alvo      : $TERRAFORM_VERSION"
    echo ""
    echo "Baixa ~30 MB da releases.hashicorp.com e substitui o binário"
    echo "em /usr/local/bin (precisa de sudo, que o CloudShell tem)."
    echo "Não afeta a infraestrutura na AWS nem o state."
    echo ""

    if [ -z "$FIAPLAB_YES" ] && [ -z "$SEM_CONFIRMA" ]; then
        read -rp "Confirma reinstalar? (s/N): " CONFIRMA
        [[ "$CONFIRMA" =~ ^[Ss]$ ]] || { echo "Cancelado."; return 0; }
    fi

    ensure_terraform --force || {
        echo ""
        echo "❌ Não foi possível instalar o Terraform $TERRAFORM_VERSION."
        return 1
    }

    # O cache de providers e os links .terraform moram no /tmp e podem
    # ter sido apagados junto; refaz de graca.
    prepare_tmp_environment
    prepare_terraform_projects

    echo ""
    echo "✅ Terraform pronto: $(terraform version 2>/dev/null | head -1)"
    echo ""

    return 0
}


# ============================================================
# ANSIBLE : recria o virtualenv do zero
#
# A ensure_ansible sai na hora se o venv estiver ok, entao a
# recriacao forcada passa por apagar o diretorio antes.
# ============================================================

cfg_ansible() {

    local CONFIRMA
    local SEM_CONFIRMA=""
    [ "$1" = "--sim" ] && SEM_CONFIRMA=1

    echo ""
    echo "========================================"
    echo " RECRIAR O AMBIENTE VIRTUAL DO ANSIBLE"
    echo "========================================"
    echo ""
    echo "Vai apagar e reinstalar:"
    echo ""
    echo "   $ANSIBLE_VENV"
    echo ""
    echo "Instala a versão fixada na lib: ansible $ANSIBLE_VERSION."
    echo "Baixa ~50 MB, ocupa ~500 MB no /tmp e leva 1-2 minutos."
    echo "Não afeta a infraestrutura na AWS nem o state do Terraform."
    echo ""

    if [ -z "$FIAPLAB_YES" ] && [ -z "$SEM_CONFIRMA" ]; then
        read -rp "Confirma recriar? (s/N): " CONFIRMA
        [[ "$CONFIRMA" =~ ^[Ss]$ ]] || { echo "Cancelado."; return 0; }
    fi

    rm -rf "$ANSIBLE_VENV"

    # Recria o diretorio e reexporta PATH/ANSIBLE_* apagados com ele.
    prepare_tmp_environment

    ensure_ansible || {
        echo ""
        echo "❌ Não foi possível instalar o Ansible."
        echo ""
        echo "   Verifique a conexão de rede do CloudShell e tente de novo."
        return 1
    }

    echo ""
    echo "✅ Ansible pronto: $("$ANSIBLE_VENV/bin/ansible" --version 2>/dev/null | head -1)"
    echo ""

    return 0
}


# ============================================================
# REFAZER : reinstala as duas ferramentas, com UMA confirmacao
#
# E o que a opcao "Ferramentas do lab" do menu principal chama
# quando o aluno quer o conserto completo. Chamar --terraform e
# --ansible em sequencia daria dois cabecalhos e dois prompts;
# aqui pergunta-se uma vez e as duas rodam com --sim.
#
# Note a escada: --garantir resolve a maioria dos casos em
# segundos (instala so o que falta); isto e o passo seguinte,
# para quando o que esta instalado esta QUEBRADO.
# ============================================================

cfg_refazer() {

    local CONFIRMA RC_TF RC_AN

    echo ""
    echo "========================================"
    echo " REFAZER AS FERRAMENTAS DO LAB"
    echo "========================================"
    echo ""
    echo "Vai reinstalar as duas, do zero:"
    echo ""
    echo "   Terraform  $TERRAFORM_VERSION   (~30 MB)"
    echo "   Ansible    $ANSIBLE_VERSION   (~50 MB, ~500 MB no /tmp)"
    echo ""
    echo "Leva 2-3 minutos. NÃO mexe na AWS: não toca em state, VM,"
    echo "bucket nem credencial -- só no /tmp desta sessão."
    echo ""
    echo "ℹ️ Se a dúvida é só \"está instalado?\", a opção 2"
    echo "   (verificar/instalar) resolve em segundos."
    echo ""

    if [ -z "$FIAPLAB_YES" ]; then
        read -rp "Confirma refazer as duas? (s/N): " CONFIRMA
        [[ "$CONFIRMA" =~ ^[Ss]$ ]] || { echo "Cancelado."; return 0; }
    fi

    cfg_terraform --sim
    RC_TF=$?

    cfg_ansible --sim
    RC_AN=$?

    # Os links .terraform e o cache moram no /tmp e podem ter ido
    # junto; refazer custa nada.
    prepare_tmp_environment
    prepare_terraform_projects

    echo "========================================"
    echo " RESULTADO"
    echo "========================================"
    echo ""

    if [ "$RC_TF" -eq 0 ]; then
        echo "   ✅ Terraform: $(terraform version 2>/dev/null | head -1)"
    else
        echo "   ❌ Terraform: falhou"
    fi

    if [ "$RC_AN" -eq 0 ]; then
        echo "   ✅ Ansible  : $("$ANSIBLE_VENV/bin/ansible" --version 2>/dev/null | head -1)"
    else
        echo "   ❌ Ansible  : falhou"
    fi

    echo ""

    if [ "$RC_TF" -ne 0 ] || [ "$RC_AN" -ne 0 ]; then
        echo "   Verifique a conexão de rede do CloudShell e tente de novo."
        echo ""
        return 1
    fi

    return 0
}


# ============================================================
# DUMP : configuracao efetiva do Ansible
# ============================================================

cfg_dump() {

    ensure_ansible || return 1

    echo ""
    echo "========================================"
    echo " CONFIGURAÇÃO EFETIVA DO ANSIBLE"
    echo "========================================"
    echo ""
    echo "(apenas o que difere do padrão)"
    echo ""

    "$ANSIBLE_VENV/bin/ansible-config" dump --only-changed

    echo ""

    return 0
}


# ============================================================
# PING : testa a conexao com as VMs do projeto
#
# Usa o mesmo inventario dos playbooks (gerado do state), para
# o teste valer o que o ansible-playbook vai encontrar.
# ============================================================

cfg_ping() {

    local PROJETO="${1:-$PROJETO_DEFAULT}"
    local TF_DIR="$CONFIG_DIR/$PROJETO"
    local KEY="$ENV_DIR/labsuser.pem"
    local RC

    if [ ! -d "$TF_DIR" ]; then
        echo ""
        echo "❌ Projeto não encontrado:"
        echo "   $TF_DIR"
        echo ""
        return 1
    fi

    ensure_ansible   || return 1
    ensure_terraform || return 1
    aws_require      || return 1
    tf_ensure_init "$PROJETO" || return 1

    if [ ! -f "$KEY" ]; then
        echo ""
        echo "❌ Chave SSH não encontrada: $KEY"
        echo ""
        return 1
    fi

    if ! tf_write_inventory "$PROJETO"; then
        echo ""
        echo "❌ Nenhuma VM no state do projeto '$PROJETO'."
        echo ""
        echo "   Crie a infraestrutura antes (criar.sh / criar-varias.sh)."
        echo ""
        return 1
    fi

    echo ""
    echo "========================================"
    echo " ANSIBLE PING ($PROJETO)"
    echo "========================================"
    echo ""
    cat "$INVENTORY_FILE"
    echo ""

    "$ANSIBLE_VENV/bin/ansible" nodes \
        -i "$INVENTORY_FILE" \
        -u ubuntu \
        --key-file "$KEY" \
        -m ping

    RC=$?

    echo ""

    if [ "$RC" -eq 0 ]; then
        echo "✅ Todas as VMs responderam."
    else
        echo "❌ Alguma VM não respondeu."
        echo ""
        echo "   Causas comuns: VM suspensa (opção 1 do menu liga),"
        echo "   IP trocado após religar (ajustar-varias.sh atualiza)"
        echo "   ou sshd ainda subindo."
    fi

    echo ""

    return "$RC"
}


# ============================================================
# AJUDA
# ============================================================

cfg_ajuda() {
    # Imprime o bloco "Uso:" do cabecalho deste arquivo, sem o "# ",
    # para a ajuda nunca divergir do codigo.
    sed -n '/^# Uso:/,/^# =\{10,\}/p' "${BASH_SOURCE[0]}" |
        grep -v '^# =' |
        sed 's/^# \{0,1\}//'
}


# ============================================================
# LINHA DE COMANDO
# ============================================================

case "$1" in

    --status|-s|status)
        cfg_status
        exit $?
        ;;

    --garantir|-g|garantir)
        cfg_garantir
        exit $?
        ;;

    --refazer|refazer)
        cfg_refazer
        exit $?
        ;;

    --terraform|-t|terraform)
        cfg_terraform
        exit $?
        ;;

    # --recriar era o nome quando este script cuidava so do Ansible.
    --ansible|-a|ansible|--recriar|-r|recriar)
        cfg_ansible
        exit $?
        ;;

    --dump|-d|dump)
        cfg_dump
        exit $?
        ;;

    --ping|-p|ping)
        cfg_ping "$2"
        exit $?
        ;;

    --ajuda|-h|--help|ajuda)
        cfg_ajuda
        exit 0
        ;;

    "")
        ;;   # segue para o menu

    *)
        echo ""
        echo "❌ Opção desconhecida: $1"
        echo ""
        cfg_ajuda
        exit 1
        ;;
esac


# ============================================================
# MENU INTERATIVO
# ============================================================

while true; do

    # O CloudShell pode ter limpado o /tmp entre as voltas do menu.
    prepare_tmp_environment >/dev/null 2>&1

    echo ""
    echo "========================================"
    echo " FERRAMENTAS DO LAB"
    echo "========================================"

    if command -v terraform >/dev/null 2>&1; then
        printf 'Terraform: ✅ %s\n' "$(terraform version 2>/dev/null | head -1)"
    else
        echo "Terraform: ❌ não instalado"
    fi

    if [ -x "$ANSIBLE_VENV/bin/ansible" ]; then
        printf 'Ansible  : ✅ %s  (pacote %s)\n' \
            "$("$ANSIBLE_VENV/bin/ansible" --version 2>/dev/null | head -1)" \
            "$(ansible_versao_instalada)"
    else
        echo "Ansible  : ❌ não instalado"
    fi

    echo "========================================"
    echo ""
    echo "1) Diagnóstico completo"
    echo "2) Verificar/instalar o que faltar (idempotente, segundos)"
    echo "3) Refazer as duas do zero (Terraform + Ansible, 2-3 min)"
    echo "4) Reinstalar só o Terraform"
    echo "5) Recriar só o ambiente virtual do Ansible"
    echo "6) Configuração efetiva do Ansible (ansible-config dump)"
    echo "7) Testar conexão com as VMs (ansible -m ping)"
    echo "0) Sair"
    echo ""

    read -rp "Escolha uma opção: " OPCAO

    case "$OPCAO" in

        1) cfg_status ;;

        2) cfg_garantir ;;

        3) cfg_refazer ;;

        4) cfg_terraform ;;

        5) cfg_ansible ;;

        6) cfg_dump ;;

        7)
            echo ""
            read -rp "Projeto [$PROJETO_DEFAULT]: " P
            cfg_ping "${P:-$PROJETO_DEFAULT}"
            ;;

        0)
            echo ""
            echo "Saindo..."
            exit 0
            ;;

        *)
            echo ""
            echo "❌ Opção inválida."
            ;;
    esac

    echo ""
    read -rp "Pressione ENTER para continuar..."

done
