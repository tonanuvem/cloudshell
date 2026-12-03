#!/bin/bash

# ============================================================
# quantidade-lote.sh - acrescenta ou remove VMs de um lote
#
# Entre "refazer 1 VM" (-replace) e "destruir o lote" (destroy) nao
# havia nada: para ficar com 4 VMs em vez de 5, o caminho era rodar
# o criar-varias.sh de novo, que reaplica o Ansible nas 5.
#
# Aqui o trabalho e um apply com outra "quantidade":
#
#     TF_VAR_quantidade=4  terraform apply
#
# O que o aluno precisa saber, e que o script mostra antes de
# confirmar:
#
#   - o recurso tem "count", entao REDUZIR remove sempre do FIM
#     (de 5 para 4 sai a fiaplab-5, nao a VM com problema -- para
#     essa, use 5) V) Refazer 1 VM);
#   - CRESCER respeita o teto de 9 instancias por regiao do AWS
#     Academy, descontando as VMs de outros lotes;
#   - as VMs que ficam nao sao tocadas: sem reboot, sem IP novo,
#     e o Ansible roda SO nas VMs novas (FIAPLAB_LIMIT).
#
# Reduzir a 0 nao e permitido: o variable.tf do projeto tem
# "validation { quantidade >= 1 }". Para acabar com o lote, D).
#
# Uso:  quantidade-lote.sh [projeto]      (default: ubuntu-vm)
# ============================================================

BIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

source "$BIN_DIR/fiaplab.lib.sh"

PROJETO="${1:-ubuntu-vm}"
TF_DIR="$CONFIG_DIR/$PROJETO"
MAX=9
REGION="${AWS_REGION:-us-east-1}"

echo ""
echo "========================================"
echo " QUANTIDADE DE VMs DO LOTE ($PROJETO)"
echo "========================================"

if [ ! -d "$TF_DIR" ]; then
    echo ""
    echo "❌ Projeto não encontrado:"
    echo "   $TF_DIR"
    exit 1
fi

# Terraform para o apply; Ansible porque crescer configura a VM nova.
prepare_tools || exit 1

aws_require || exit 1

if ! get_account_id; then
    echo "❌ Não foi possível identificar a conta AWS."
    exit 1
fi

# ------------------------------------------------------------
# 1. Lote (com um lote so, nao pergunta)
# ------------------------------------------------------------

tf_pick_batch "$PROJETO" || exit 0
LOTE="$TF_PICK_BATCH"

echo ""
echo ">> Lendo o state do lote ${LOTE:-(padrão)}..."

# Faz o init no lote e exporta TF_VAR_ec2_name/TF_VAR_quantidade com
# o que o lote tem hoje (nao mexer nessas duas e perder o lote).
lote_prepara "$PROJETO" "$LOTE" || exit 1

ATUAL="$LOTE_QTD"
SUFIXO_NOME="${LOTE:-aluno}"
PREFIXO="${FIAPLAB_NAME_FILTER%-*}"

# ------------------------------------------------------------
# 2. Quanto cabe (teto de 9 por regiao, do AWS Academy)
#
# Conta as ligadas na regiao e desconta as DESTE lote: as de outros
# lotes continuam ocupando vaga, as nossas serao substituidas pelo
# proprio apply.
# ------------------------------------------------------------

RUN_TOTAL=$(aws ec2 describe-instances --region "$REGION" \
    --filters "Name=instance-state-name,Values=running" \
    --query 'length(Reservations[].Instances[])' --output text 2>/dev/null)

RUN_LOTE=$(aws ec2 describe-instances --region "$REGION" \
    --filters "Name=tag:Name,Values=${PREFIXO}-*-${SUFIXO_NOME}" \
              "Name=instance-state-name,Values=running" \
    --query 'length(Reservations[].Instances[])' --output text 2>/dev/null)

[[ "$RUN_TOTAL" =~ ^[0-9]+$ ]] || RUN_TOTAL=0
[[ "$RUN_LOTE"  =~ ^[0-9]+$ ]] || RUN_LOTE=0

OUTRAS=$((RUN_TOTAL - RUN_LOTE))
[ "$OUTRAS" -lt 0 ] && OUTRAS=0

MAX_NOVO=$((MAX - OUTRAS))
[ "$MAX_NOVO" -gt "$MAX" ] && MAX_NOVO="$MAX"

# ------------------------------------------------------------
# 3. Estado atual na tela
# ------------------------------------------------------------

echo ""
echo "Lote    : ${LOTE:-(padrão)}"
echo "Região  : $REGION"
echo "VMs hoje: $ATUAL"
echo ""

terraform -chdir="$TF_DIR" show -json 2>/dev/null |
    jq -r '.. | objects | select(.type? == "aws_instance") |
           [ (.index // 0), (.values.tags.Name // "?"),
             (.values.public_ip // "-") ] | @tsv' 2>/dev/null |
    sort -t"$(printf '\t')" -k1,1n |
    awk -F'\t' '{ printf "   %-22s %s\n", $2, $3 }'

echo ""
echo "Teto da região: $MAX (há $OUTRAS VM(s) de outros recursos ligada(s))"
echo "Pode ir até   : $MAX_NOVO VM(s) neste lote"
echo ""

if [ "$MAX_NOVO" -lt 1 ]; then
    echo "❌ Sem vaga na região: já há $OUTRAS instância(s) ligada(s)"
    echo "   fora deste lote (limite de $MAX). Suspenda ou destrua algo."
    lote_restaura_padrao "$PROJETO"
    exit 1
fi

read -rp "Nova quantidade de VMs [1-$MAX_NOVO, ENTER cancela]: " NOVO

if [ -z "$NOVO" ]; then
    echo "Cancelado."
    lote_restaura_padrao "$PROJETO"
    exit 0
fi

if ! [[ "$NOVO" =~ ^[0-9]+$ ]] || [ "$NOVO" -lt 1 ] || [ "$NOVO" -gt "$MAX_NOVO" ]; then
    echo ""
    echo "❌ Quantidade inválida. Informe um número de 1 a $MAX_NOVO."
    echo "   (para acabar com o lote, use a opção D do menu 5)"
    lote_restaura_padrao "$PROJETO"
    exit 1
fi

if [ "$NOVO" -eq "$ATUAL" ]; then
    echo ""
    echo "O lote já tem $ATUAL VM(s). Nada a fazer."
    lote_restaura_padrao "$PROJETO"
    exit 0
fi

# ------------------------------------------------------------
# 4. Confirmacao, nomeando o que entra ou sai
# ------------------------------------------------------------

NOVAS=()
SAEM=()

if [ "$NOVO" -gt "$ATUAL" ]; then

    for ((i = ATUAL + 1; i <= NOVO; i++)); do
        NOVAS+=("${PREFIXO}-${i}-${SUFIXO_NOME}")
    done

    echo ""
    echo "----------------------------------------"
    echo " CRESCER: $ATUAL → $NOVO VM(s)"
    echo "----------------------------------------"
    echo ""
    echo "Serão criadas:"
    printf '   + %s\n' "${NOVAS[@]}"
    echo ""
    echo "As $ATUAL VM(s) atuais não são tocadas: sem reboot, sem IP novo."
    echo "O Ansible roda só nas VMs novas."

else

    # O count remove sempre do fim. Dizer QUAIS saem e o ponto mais
    # importante desta tela: quem pede "remover a VM com problema"
    # perde outra se nao ler isto.
    for ((i = NOVO + 1; i <= ATUAL; i++)); do
        SAEM+=("${PREFIXO}-${i}-${SUFIXO_NOME}")
    done

    echo ""
    echo "----------------------------------------"
    echo " REDUZIR: $ATUAL → $NOVO VM(s)"
    echo "----------------------------------------"
    echo ""
    echo "Serão DESTRUÍDAS (o Terraform remove sempre as últimas):"
    printf '   - %s\n' "${SAEM[@]}"
    echo ""
    echo "Tudo que estiver só dentro delas será perdido."
    echo "As outras $NOVO VM(s) ficam intactas."
    echo ""
    echo "ℹ️ Para trocar uma VM específica por uma nova (sem mudar a"
    echo "   quantidade), use 5) → V) Refazer 1 VM."
fi

echo ""
read -rp "Confirma? (s/N): " CONFIRMA

if [[ ! "$CONFIRMA" =~ ^[Ss]$ ]]; then
    echo "Cancelado."
    lote_restaura_padrao "$PROJETO"
    exit 0
fi

# ------------------------------------------------------------
# 5. apply com a nova quantidade
# ------------------------------------------------------------

export TF_VAR_quantidade="$NOVO"

echo ""
# Reduzir destroi as ultimas VMs: libera antes o tunel do vscode.dev delas.
if [ "$NOVO" -lt "$ATUAL" ]; then
    vscode_liberar_com_titulo vscode_liberar_nomes "${SAEM[@]}"
fi

echo ">> Terraform apply (quantidade=$NOVO)..."
echo ""

tf_run_unlock "$TF_DIR" apply -auto-approve -input=false

RC=$?

if [ "$RC" -ne 0 ]; then
    echo ""
    echo "❌ Terraform terminou com erro; o lote pode estar pela metade."
    echo "   Rode  ./ip  para ver o que existe agora."
    lote_restaura_padrao "$PROJETO"
    exit "$RC"
fi

echo ""
echo "✅ Lote ${LOTE:-(padrão)} agora tem $NOVO VM(s)."

# ------------------------------------------------------------
# 6. Reduziu: acabou. Cresceu: configurar SO as VMs novas.
# ------------------------------------------------------------

if [ "$NOVO" -lt "$ATUAL" ]; then
    echo ""
    lote_restaura_padrao "$PROJETO"
    exit 0
fi

# IP novo reaproveitado do pool do lab: chave antiga no known_hosts
# faria o ssh/scp do ajustar.sh abortar.
reset_known_hosts

echo ""
echo ">> Aguardando as VMs novas aceitarem SSH..."

for NOME in "${NOVAS[@]}"; do

    IP="$(
        aws ec2 describe-instances \
            --filters "Name=tag:Name,Values=$NOME" \
                      "Name=instance-state-name,Values=running" \
            --query 'Reservations[].Instances[].PublicIpAddress' \
            --output text 2>/dev/null | tr '\t' '\n' |
        grep -vE '^(None)?$' | head -1
    )"

    if [ -z "$IP" ]; then
        echo "   ⚠️ não achei o IP de $NOME; seguindo."
        continue
    fi

    echo "   $NOME → $IP"
    wait_for_ssh "$IP" || echo "   ⚠️ $NOME não respondeu a tempo; seguindo."
done

echo ""

AJUSTAR="$TF_DIR/ajustar.sh"

if [ ! -f "$AJUSTAR" ]; then
    echo "ℹ️ O projeto não tem ajustar.sh; as VMs novas subiram sem configuração."
    lote_restaura_padrao "$PROJETO"
    exit 0
fi

echo "========================================"
echo " CONFIGURANDO AS VMs NOVAS"
echo "========================================"
echo ""

# FIAPLAB_LIMIT vira "--limit" do ansible-playbook no ajustar.sh do
# projeto: as etapas rodam SO nas VMs novas, e as antigas, que ja
# estao prontas, nao sao mexidas.
LIMITE="$(IFS=,; echo "${NOVAS[*]}")"

export FIAPLAB_INVENTORY="$INVENTORY_DIR/${PROJETO}${LOTE:+-$LOTE}.hosts"
export FIAPLAB_LIMIT="$LIMITE"

mkdir -p "$INVENTORY_DIR"

( cd "$TF_DIR" && bash "$AJUSTAR" )

RC=$?

unset FIAPLAB_LIMIT

lote_restaura_padrao "$PROJETO"

echo ""
if [ "$RC" -eq 0 ]; then
    echo "========================================"
    echo " ✅ $NOVO VM(s) no lote, as novas configuradas."
    echo "========================================"
    echo ""
    echo "   Rode  ./ip  para ver as URLs do code-server."
else
    echo "========================================"
    echo " ⚠️ VMs criadas, mas a configuração teve erro."
    echo "========================================"
    echo ""
    echo "   Para tentar a configuração de novo:"
    echo "   ajustar-varias.sh $PROJETO"
fi
echo ""

exit "$RC"
