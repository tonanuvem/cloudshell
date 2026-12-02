#!/bin/bash

# ============================================================
# porte-lote.sh - troca o instance_type das VMs de um lote
#
# O projeto ja tem a variavel ("instance_type", default t2.large no
# variable.tf), entao a troca e um apply com outra variavel:
#
#     TF_VAR_instance_type=t2.xlarge  terraform apply
#
# Tres coisas que o aluno precisa saber, e que o script trata:
#
# 1. NAO destroi a VM. Trocar o tipo e alteracao in place: o
#    provider PARA a instancia, modifica o tipo e LIGA de novo. O
#    disco e os dados sobrevivem. Mas, como e stop/start, o IP
#    publico MUDA -- por isso o script limpa o known_hosts e mostra
#    os IPs novos no fim.
#
# 2. Vale para TODAS as VMs do lote. instance_type e uma variavel
#    unica para o "count" inteiro; porte por VM exigiria for_each.
#
# 3. O AWS Academy costuma liberar so as familias t2 e t3. Pedir um
#    r5 volta UnauthorizedOperation no meio do apply, com o lote
#    parado. Por isso o dry-run (ec2_tipo_permitido) roda ANTES:
#    descobre de graca, sem criar nada.
#
# Uso:  porte-lote.sh [projeto]      (default: ubuntu-vm)
# ============================================================

BIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

source "$BIN_DIR/fiaplab.lib.sh"

PROJETO="${1:-ubuntu-vm}"
TF_DIR="$CONFIG_DIR/$PROJETO"

echo ""
echo "========================================"
echo " PORTE DAS VMs DO LOTE ($PROJETO)"
echo "========================================"

if [ ! -d "$TF_DIR" ]; then
    echo ""
    echo "❌ Projeto não encontrado:"
    echo "   $TF_DIR"
    exit 1
fi

# So Terraform: trocar o porte nao reconfigura nada por Ansible (o
# software continua no disco).
prepare_tools_tf || exit 1

aws_require || exit 1

if ! get_account_id; then
    echo "❌ Não foi possível identificar a conta AWS."
    exit 1
fi

# ------------------------------------------------------------
# 1. Lote
# ------------------------------------------------------------

tf_pick_batch "$PROJETO" || exit 0
LOTE="$TF_PICK_BATCH"

echo ""
echo ">> Lendo o state do lote ${LOTE:-(padrão)}..."

lote_prepara "$PROJETO" "$LOTE" || exit 1

QTD="$LOTE_QTD"
TIPO_ATUAL="$(tf_lote_tipo "$PROJETO")"
AMI="$(tf_lote_ami "$PROJETO")"
SUBNET="$(tf_lote_subnet "$PROJETO")"

echo ""
echo "Lote  : ${LOTE:-(padrão)}  (${QTD} VM(s))"
echo "Porte : ${TIPO_ATUAL:-desconhecido}"
echo ""

terraform -chdir="$TF_DIR" show -json 2>/dev/null |
    jq -r '.. | objects | select(.type? == "aws_instance") |
           [ (.index // 0), (.values.tags.Name // "?"),
             (.values.instance_type // "?"),
             (.values.public_ip // "-") ] | @tsv' 2>/dev/null |
    sort -t"$(printf '\t')" -k1,1n |
    awk -F'\t' '{ printf "   %-22s %-12s %s\n", $2, $3, $4 }'

# ------------------------------------------------------------
# 2. Escolha do porte
#
# A lista comeca pelas familias que o Academy libera; as outras
# ficam na opcao "outro", e o dry-run decide.
# ------------------------------------------------------------

echo ""
echo "Portes sugeridos:"
echo ""
echo "   1) t2.large     2 vCPU    8 GB   (padrão do lab)"
echo "   2) t2.xlarge    4 vCPU   16 GB   (mais CPU, família liberada)"
echo "   3) t3.large     2 vCPU    8 GB   (geração nova, mais barata que t2)"
echo "   4) t3.xlarge    4 vCPU   16 GB"
echo "   5) m5.large     2 vCPU    8 GB   (performance fixa, sem crédito de CPU)"
echo "   6) r5.large     2 vCPU   16 GB   (memória; mesmo nº de CPUs do t2.large)"
echo "   O) outro (digitar o tipo)"
echo "   C) cancelar"
echo ""

read -rp "Novo porte: " ESC

case "$ESC" in
    1) TIPO_NOVO="t2.large"  ;;
    2) TIPO_NOVO="t2.xlarge" ;;
    3) TIPO_NOVO="t3.large"  ;;
    4) TIPO_NOVO="t3.xlarge" ;;
    5) TIPO_NOVO="m5.large"  ;;
    6) TIPO_NOVO="r5.large"  ;;
    [Oo])
        read -rp "Tipo da instância (ex.: c5.xlarge): " TIPO_NOVO
        ;;
    *)
        echo "Cancelado."
        lote_restaura_padrao "$PROJETO"
        exit 0
        ;;
esac

if ! [[ "$TIPO_NOVO" =~ ^[a-z0-9]+\.[a-z0-9]+$ ]]; then
    echo ""
    echo "❌ Tipo inválido: $TIPO_NOVO"
    lote_restaura_padrao "$PROJETO"
    exit 1
fi

if [ "$TIPO_NOVO" = "$TIPO_ATUAL" ]; then
    echo ""
    echo "O lote já usa $TIPO_ATUAL. Nada a fazer."
    lote_restaura_padrao "$PROJETO"
    exit 0
fi

# ------------------------------------------------------------
# 3. Dry-run: a conta libera esse tipo?
# ------------------------------------------------------------

echo ""
echo ">> Testando se a conta permite $TIPO_NOVO (dry-run, não cria nada)..."
echo ""

ec2_tipo_permitido "$TIPO_NOVO" "$AMI" "$SUBNET"
RC_DRY=$?

if [ "$RC_DRY" -eq 1 ] || [ "$RC_DRY" -eq 2 ]; then
    echo ""
    echo "Nada foi alterado. Escolha um tipo das famílias t2/t3."
    lote_restaura_padrao "$PROJETO"
    exit 1
fi

if [ "$RC_DRY" -eq 3 ]; then
    echo ""
    read -rp "Não deu para confirmar. Tentar o apply mesmo assim? (s/N): " INSISTE
    [[ "$INSISTE" =~ ^[Ss]$ ]] || {
        echo "Cancelado."
        lote_restaura_padrao "$PROJETO"
        exit 0
    }
fi

# ------------------------------------------------------------
# 4. Confirmacao
# ------------------------------------------------------------

echo ""
echo "----------------------------------------"
echo " Lote    : ${LOTE:-(padrão)}"
echo " VMs     : $QTD  (todas)"
echo " Porte   : ${TIPO_ATUAL:-?}  →  $TIPO_NOVO"
echo "----------------------------------------"
echo ""
echo "O que acontece em CADA VM do lote:"
echo ""
echo "   • é parada, tem o tipo alterado e volta a ligar"
echo "   • o disco e os dados são preservados (não é recriação)"
echo "   • o IP público MUDA -- o code-server muda de URL"
echo ""
echo "Leva ~1 min por VM. O disco continua com $(terraform -chdir="$TF_DIR" show -json 2>/dev/null | jq -r '.. | objects | select(.type? == "aws_instance") | .values.root_block_device[0].volume_size? // empty' 2>/dev/null | head -1) GB."
echo ""
echo "⚠️ Porte maior gasta mais crédito do AWS Academy por hora."
echo ""

read -rp "Confirma trocar o porte das $QTD VM(s)? (s/N): " CONFIRMA

if [[ ! "$CONFIRMA" =~ ^[Ss]$ ]]; then
    echo "Cancelado."
    lote_restaura_padrao "$PROJETO"
    exit 0
fi

# ------------------------------------------------------------
# 5. apply
# ------------------------------------------------------------

export TF_VAR_instance_type="$TIPO_NOVO"

echo ""
echo ">> Terraform apply (instance_type=$TIPO_NOVO)..."
echo ""

tf_run_unlock "$TF_DIR" apply -auto-approve -input=false

RC=$?

if [ "$RC" -ne 0 ]; then
    echo ""
    echo "❌ Terraform terminou com erro."
    echo ""
    echo "   Parte das VMs pode estar no porte novo e parte no antigo."
    echo "   Rode esta opção de novo para terminar, ou ./ip para ver"
    echo "   o estado atual."
    lote_restaura_padrao "$PROJETO"
    exit "$RC"
fi

# Stop/start troca o IP publico, e o pool do lab reaproveita IPs:
# chave antiga no known_hosts quebraria o ssh e o Ansible.
reset_known_hosts

echo ""
echo "✅ Porte alterado para $TIPO_NOVO."
echo ""
echo "IPs novos:"
echo ""

terraform -chdir="$TF_DIR" apply -refresh-only -auto-approve -input=false >/dev/null 2>&1

terraform -chdir="$TF_DIR" show -json 2>/dev/null |
    jq -r '.. | objects | select(.type? == "aws_instance") |
           [ (.index // 0), (.values.tags.Name // "?"),
             (.values.public_ip // "-") ] | @tsv' 2>/dev/null |
    sort -t"$(printf '\t')" -k1,1n |
    awk -F'\t' -v porta="${CODE_SERVER_PORT}" \
        '{ printf "   %-22s http://%s:%s\n", $2, $3, porta }'

lote_restaura_padrao "$PROJETO"

echo ""
echo "   senha do code-server: ${CODE_SERVER_PASSWORD}"
echo ""
echo "ℹ️ O software das VMs não foi reinstalado (o disco é o mesmo)."
echo "   Se alguma VM não responder, use 5) → V) Refazer 1 VM."
echo ""

exit 0
