#!/bin/bash

# ============================================================
# FIAP LAB - MENU (simplificado)
#
# Foco: manter a VM do code-server sempre disponivel ao aluno.
#
# A infraestrutura ja e criada pelo init.sh, entao este menu nao
# recria nem lista/troca projetos. O projeto e fixo (ubuntu-vm,
# retomado do cache ~/.fiaplab).
#
# Sairam do menu, para simplificar: Criar, Ansible, Mostrar IP e
# Trocar projeto. As opcoes restantes foram renumeradas de 1 a 4:
# 1) Ligar  2) Suspender  3) Conectar  4) Destruir/Refazer.
#
# Os comandos criar/destruir/ansible/status/ip continuam
# instalados e genericos, para uso futuro com as demais subpastas
# do repositorio config.
# ============================================================

# Localiza o proprio diretorio (bin/) para achar a lib e os
# scripts irmaos, sem depender de copias no $HOME.
BIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

source "$BIN_DIR/fiaplab.lib.sh"

# Projeto unico: retomado do cache, com default ubuntu-vm.
CURRENT_PROJECT="$(cfg_get LAST_PROJECT)"
[ -n "$CURRENT_PROJECT" ] || CURRENT_PROJECT="ubuntu-vm"


pause_menu() {
    echo ""
    read -rp "Pressione ENTER para continuar..."
}


# ============================================================
# EXECUTAR UM COMANDO DO PROJETO
# ============================================================

run_operation() {

    local SCRIPT="$1"

    aws_require || return 1

    echo ""

    "$BIN_DIR/$SCRIPT" "$CURRENT_PROJECT"

    local RC=$?

    echo ""

    if [ "$RC" -eq 0 ]; then
        echo "========================================"
        echo " Operação concluída."
        echo "========================================"
    else
        echo "========================================"
        echo " ⚠️ Operação terminou com erro."
        echo "========================================"
    fi

    return "$RC"
}


# ============================================================
# DESTRUIR OU REFAZER (submenu da opcao 4)
# ============================================================

destruir_ou_refazer() {

    echo ""
    echo "========================================"
    echo " DESTRUIR OU REFAZER AMBIENTE"
    echo "========================================"
    echo ""
    echo " D) Destruir      - remove a VM e a infraestrutura (não recria)"
    echo " R) Refazer       - destrói e recria o ambiente do zero"
    # V e T so aparecem para quem tem mais de uma VM.
    #
    # T porque com uma VM nao tem uso: crescer e trabalho do
    # criar-varias.sh e reduzir a 0 o Terraform proibe (validation
    # quantidade >= 1).
    #
    # V por decisao de aula: para o aluno de uma VM so, o conserto
    # bom e o R, que recria o ambiente INTEIRO (VPC, subnet, SG e VM)
    # e nao deixa resto de erro anterior. O V conserta so a instancia
    # e preserva a rede -- util quando ha outras VMs que nao devem ser
    # derrubadas, inutil (e confuso) quando a VM e unica. Quem precisa
    # dele fora do menu: bin/refazer-vm.sh.
    #
    # P entra na mesma condicao, tambem por decisao de aula: quem muda
    # o porte e o professor, e porte maior gasta mais credito do
    # Academy por hora.
    #
    # O sinal vem do nome das VMs (fiaplab-<n>-<lote>), uma chamada ao
    # entrar aqui -- nao a cada volta do menu. E "mais de uma VM", nao
    # "mais de um lote", porque pelo caminho que economiza quota de
    # VPC (varias VMs no lote padrao, sem sufixo) o professor tem um
    # lote so -- contar lotes esconderia as opcoes dele.
    local TOTAL_VMS
    TOTAL_VMS=$(fiaplab_instances | grep -c . 2>/dev/null)
    [[ "$TOTAL_VMS" =~ ^[0-9]+$ ]] || TOTAL_VMS=0

    if [ "$TOTAL_VMS" -gt 1 ]; then
        echo " V) Refazer 1 VM  - recria só uma VM do lote (as outras ficam)"
        echo " T) Quantidade    - acrescenta ou remove VMs do lote"
        echo " P) Porte das VMs - troca o tipo da instância (todas do lote)"
    fi
    echo " L) Limpeza geral - ⚠️ remove TODOS os recursos do lab na conta"
    echo " C) Cancelar"
    echo ""

    local OP CONFIRMA RC LOTE QTD_LOTE
    local -a LOTES_D=()

    if [ "$TOTAL_VMS" -gt 1 ]; then
        read -rp "Escolha [D/R/V/T/P/L/C]: " OP
    else
        read -rp "Escolha [D/R/L/C]: " OP
    fi

    case "$OP" in

        [Dd])
            aws_require || return 1

            # Com mais de um lote (criar-varias.sh com sufixo), o
            # destruir.sh sozinho mexeria SO no lote padrao e deixaria
            # os outros de pe sem avisar. O destruir-varias.sh lista os
            # lotes, aceita um ou todos e apaga o state de cada um.
            mapfile -t LOTES_D < <(tf_list_batches "$CURRENT_PROJECT")

            if [ "${#LOTES_D[@]}" -gt 1 ]; then
                echo ""
                echo "Há ${#LOTES_D[@]} lotes deste projeto no ambiente."
                echo "Escolha o lote (ou TODOS) na lista a seguir."
                "$BIN_DIR/destruir-varias.sh"
                return $?
            fi

            read -rp "Confirma DESTRUIR tudo? (s/N): " CONFIRMA
            [[ "$CONFIRMA" =~ ^[Ss]$ ]] || { echo "Cancelado."; return 0; }

            run_operation "destruir.sh"
            ;;

        [Rr])
            aws_require || return 1

            # Refazer age em UM lote (um state) por vez. Com varios, o
            # aluno escolhe; com um so, o tf_pick_batch nao pergunta.
            prepare_tools_tf >/dev/null 2>&1

            tf_pick_batch "$CURRENT_PROJECT" || return 0
            LOTE="$TF_PICK_BATCH"

            # Quantas VMs o lote tem hoje: sem isto, o criar.sh usa o
            # default da variavel (1) e um lote de 5 VMs voltaria com
            # uma, silenciosamente.
            QTD_LOTE="$(tf_batch_size "$CURRENT_PROJECT" "$LOTE")"

            echo ""
            echo "Refazer vai DESTRUIR e recriar do zero:"
            echo "   projeto : $CURRENT_PROJECT"
            echo "   lote    : ${LOTE:-(padrão)}"
            echo "   VMs     : ${QTD_LOTE:-1}"
            echo ""
            read -rp "Confirma REFAZER? (s/N): " CONFIRMA
            [[ "$CONFIRMA" =~ ^[Ss]$ ]] || { echo "Cancelado."; return 0; }

            echo ""
            echo ">> Destruindo ambiente atual..."
            echo ""
            "$BIN_DIR/destruir.sh" "$CURRENT_PROJECT" "$LOTE"

            echo ""
            echo ">> Recriando ambiente..."
            echo ""
            reset_known_hosts

            if [ -n "$QTD_LOTE" ]; then
                TF_VAR_quantidade="$QTD_LOTE" \
                    "$BIN_DIR/criar.sh" "$CURRENT_PROJECT" "$LOTE"
            else
                "$BIN_DIR/criar.sh" "$CURRENT_PROJECT" "$LOTE"
            fi

            RC=$?

            echo ""
            if [ "$RC" -eq 0 ]; then
                cfg_set LAST_PROJECT "$CURRENT_PROJECT"
                echo "========================================"
                echo " ✅ Ambiente recriado."
                echo "========================================"
            else
                echo "========================================"
                echo " ❌ Falha ao recriar o ambiente."
                echo "========================================"
            fi

            return "$RC"
            ;;

        [Vv])
            # Escondida com uma VM so (ver o TOTAL_VMS acima); se o
            # aluno digitar V de qualquer forma, manda para o R.
            if [ "$TOTAL_VMS" -le 1 ]; then
                echo ""
                echo "Há só uma VM no ambiente."
                echo ""
                echo "Para consertá-la, use R) Refazer: recria o ambiente"
                echo "inteiro do zero (VPC, subnet, security group e VM),"
                echo "sem deixar resto de erro anterior."
                return 0
            fi

            # Cirurgico: terraform apply -replace numa instancia so.
            # O refazer-vm.sh escolhe lote e VM, recria e reconfigura
            # apenas ela -- as outras VMs do lote nem reiniciam.
            "$BIN_DIR/refazer-vm.sh" "$CURRENT_PROJECT"
            return $?
            ;;

        [Tt])
            # Escondida com uma VM so (ver o TOTAL_VMS acima); se o
            # aluno digitar T de qualquer forma, avisa em vez de rodar.
            if [ "$TOTAL_VMS" -le 1 ]; then
                echo ""
                echo "Há só uma VM no ambiente: nada a redimensionar."
                echo "Para criar mais, use:  bin/criar-varias.sh"
                return 0
            fi

            "$BIN_DIR/quantidade-lote.sh" "$CURRENT_PROJECT"
            return $?
            ;;

        [Pp])
            if [ "$TOTAL_VMS" -le 1 ]; then
                echo ""
                echo "Opção disponível a partir de duas VMs no ambiente."
                echo ""
                echo "O porte padrão do lab (t2.large) atende a VM única."
                echo "Se precisar mudar mesmo assim:  bin/porte-lote.sh"
                return 0
            fi

            # Troca o instance_type de TODAS as VMs do lote: e uma
            # variavel unica do count. Para-liga cada VM (disco
            # preservado, IP novo) e testa antes se a conta do Academy
            # permite o tipo pedido.
            "$BIN_DIR/porte-lote.sh" "$CURRENT_PROJECT"
            return $?
            ;;

        [Ll])
            echo ""
            echo "========================================"
            echo " ⚠️  LIMPEZA GERAL"
            echo "========================================"
            echo ""
            echo "Isto REMOVE TODOS os recursos do laboratório na conta"
            echo "${ACCOUNT_ID:-} — inclusive a VM do code-server e QUALQUER"
            echo "outra EC2/VPC não-default em us-east-1 e us-west-2, além"
            echo "do bucket de state e dos arquivos locais."
            echo ""
            echo "Ação IRREVERSÍVEL."
            echo ""
            read -rp "Para confirmar, digite LIMPAR: " CONFIRMA
            [ "$CONFIRMA" = "LIMPAR" ] || { echo "Cancelado."; return 0; }

            aws_require || return 1

            # Libera o nome do tunel do vscode.dev de cada VM ligada.
            vscode_liberar_com_titulo vscode_liberar_nomes \
                $(fiaplab_running_name_ip | cut -f1)

            deep_clean
            RC=$?

            cfg_set LAST_PROJECT "" 2>/dev/null

            return "$RC"
            ;;

        *)
            echo "Cancelado."
            ;;
    esac
}


# ============================================================
# INICIALIZACAO
# ============================================================

# Mantem os dois repos do lab em dia antes de abrir o menu: o config
# (playbooks, .tf, ajustar.sh de cada projeto) e este (bin/). Sem o
# config aqui, uma correcao de playbook so chegava ao aluno rodando o
# init.sh de novo -- e as acoes do menu (criar/refazer/credenciais)
# usam justamente o ajustar.sh do config. Detalhes e variaveis:
# repos_update na lib.
repos_update "$BIN_DIR/fiaplab.sh" "$@"

# Boot leve: so prepara o /tmp (rapido). Terraform e Ansible sao
# instalados sob demanda pelas acoes que precisam (criar/destruir/
# refazer), para abrir o menu nao esperar download a cada sessao.
prepare_tmp_environment

aws_require

if ! get_account_id; then
    echo ""
    echo "❌ Não foi possível identificar a conta AWS."
    echo ""
    echo "Verifique se o laboratório está iniciado no AWS Academy"
    echo "('Start Lab', círculo verde) e reabra o CloudShell."
    echo ""
    pause_menu
    exit 1
fi


# ============================================================
# MENU PRINCIPAL
# ============================================================

# Limpa host keys antigas de VMs recriadas antes de qualquer conexao.
reset_known_hosts

# No boot, ja mantem as credenciais da VM atualizadas (best-effort, sem
# prompt: se a sessao expirou ou a VM esta parada, apenas ignora). So
# imprime quando algo muda -- VM que ja usa a LabRole fica em silencio.
refresh_vm_credentials auto

# Endereco do VS Code Tunnel de cada VM, para o cabecalho (best-effort).
vscode_sync_cache >/dev/null 2>&1

while true; do

    # O CloudShell pode ter limpado o /tmp entre sessoes (rapido).
    prepare_tmp_environment >/dev/null 2>&1

    echo ""
    echo "========================================"
    echo " FIAP LAB"
    echo "========================================"
    echo "Conta AWS   : ${ACCOUNT_ID:-desconhecida}"
    echo "----------------------------------------"
    # Status ao vivo via AWS CLI (rapido): VM do lab + EC2 ligadas.
    show_vm_status
    echo "========================================"
    echo ""
    echo "1) Ligar VM"
    echo "2) Suspender VM"
    echo "3) Conectar via SSH"
    echo "4) Atualizar credenciais na VM"
    echo "5) Destruir ou Refazer ambiente"
    echo "6) Ferramentas do lab (Terraform/Ansible)"
    echo "7) VS Code no navegador (vscode.dev)"
    echo "0) Sair"
    echo ""

    read -rp "Escolha uma opção: " OPCAO

    case "$OPCAO" in

        1)
            # Liga as VMs do lab, ciente do estado (sem religar o que
            # ja esta ligado). Com mais de uma VM no ambiente, o
            # vm_pick deixa escolher -- ENTER aceita "todas", que e o
            # que a turma quer na maioria das aulas. Com uma VM so,
            # nao pergunta nada.
            if aws_require; then
                echo ""
                echo "========================================"
                echo " LIGAR VM"
                echo "========================================"
                if vm_pick "Ligar" all todas; then
                    vm_start "${VM_PICK_IDS[@]}"
                fi
            fi
            pause_menu
            ;;

        2)
            if aws_require; then
                echo ""
                echo "========================================"
                echo " SUSPENDER VM"
                echo "========================================"
                if vm_pick "Suspender" all todas; then
                    vm_stop "${VM_PICK_IDS[@]}"
                fi
            fi
            pause_menu
            ;;

        3)
            # Sem o "1" fixo: o conectar.sh escolhe a VM (ou pergunta,
            # se houver mais de uma em execucao). Antes, com vários
            # lotes, esta opcao so alcancava a primeira VM.
            if aws_require; then
                echo ""
                "$BIN_DIR/conectar.sh" "$CURRENT_PROJECT"
            fi
            pause_menu
            ;;

        4)
            # Sem guard de aws_require: o refresh cuida da credencial
            # (e oferece entrada manual se o token automático falhar).
            echo ""
            echo "========================================"
            echo " ATUALIZAR CREDENCIAIS NA VM"
            echo "========================================"
            echo ""
            # Garante Terraform e Ansible no CloudShell (best-effort;
            # não bloqueia o refresh se a instalação falhar).
            echo ">> Verificando Terraform e Ansible..."
            prepare_tools || echo "   ⚠️ Não foi possível preparar todas as ferramentas; seguindo."
            refresh_vm_credentials
            pause_menu
            ;;

        5)
            destruir_ou_refazer
            pause_menu
            ;;

        6)
            # Ferramentas do CloudShell, nao da AWS: o config.sh so
            # mexe no /tmp (binario do Terraform, virtualenv do
            # Ansible, links .terraform), entao nao entrou no item 5,
            # onde TODAS as opcoes destroem recurso na conta.
            #
            # Abre o menu do config.sh em vez de reinstalar direto: ele
            # tem a ordem que conserta mais rapido -- diagnostico,
            # depois "instalar o que faltar" (segundos) e so no fim
            # refazer as duas do zero (2-3 min).
            #
            # Sem aws_require: funciona com credencial vencida, que e
            # justamente quando o aluno vem consertar ferramenta.
            "$BIN_DIR/config.sh"
            ;;

        7)
            # Alternativa ao http://IP:8099 para redes que bloqueiam o
            # IP da AWS: VS Code Tunnel, aberto pela propria VM. O
            # trabalho e do vscode.sh do repo config, rodado na VM.
            if aws_require; then
                "$BIN_DIR/vscode.sh"
            fi
            pause_menu
            ;;

        0)
            echo ""
            echo "Saindo..."
            exit 0
            ;;

        *)
            echo ""
            echo "❌ Opção inválida."
            pause_menu
            ;;
    esac

done
