#!/bin/bash

# Localiza o proprio diretorio (bin/) para achar a lib e os
# scripts irmaos, sem depender de copias no $HOME.
BIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

source "$BIN_DIR/fiaplab.lib.sh"

PROJECT="$1"
SUFIXO="$2"   # opcional: nome do lote (state proprio + tag fiaplab-N-<sufixo>)

if [ -z "$PROJECT" ]; then
    echo "Uso: ~/criar.sh <projeto> [sufixo]"
    exit 1
fi

# Com sufixo, as VMs recebem esse ec2_name (tag fiaplab-N-<sufixo>) e o
# state fica isolado por lote. Sem sufixo, mantem o padrao (aluno).
[ -n "$SUFIXO" ] && export TF_VAR_ec2_name="$SUFIXO"

TF_DIR="$CONFIG_DIR/$PROJECT"

if [ ! -d "$TF_DIR" ]; then
    echo "❌ Projeto não encontrado:"
    echo "   $TF_DIR"
    exit 1
fi

if ! find "$TF_DIR" -maxdepth 1 -type f -name "*.tf" | grep -q .; then
    echo "❌ O diretório não possui arquivos Terraform:"
    echo "   $TF_DIR"
    exit 1
fi

# Credencial renovada agora, nao no boot do init.sh.
# Garante Terraform e Ansible instalados (o ajustar.sh usa Ansible),
# para o script funcionar rodado direto -- e nao so pelo menu.
prepare_tools || exit 1

aws_require || exit 1

if ! get_account_id; then
    echo "❌ Não foi possível identificar a conta AWS."
    exit 1
fi

TFSTATE_KEY="$(tf_state_key "$PROJECT" "$SUFIXO")"

# ------------------------------------------------------------
# GUARDA DA QUANTIDADE
#
# "quantidade" tem default 1 no variable.tf do projeto, e o apply
# honra o default quando ninguem passa a variavel. Ou seja, um lote
# com 5 VMs criado pelo criar-varias.sh (que por padrao NAO usa
# sufixo, entao mora no state padrao) voltava para 1 VM -- destruindo
# 4 -- quando alguem rodava este script sem TF_VAR_quantidade. E o
# init.sh faz exatamente isso: "criar.sh ubuntu-vm", seco, que o
# aluno roda de novo ao reabrir a sessao "para consertar".
#
# Entao, sem a variavel, a quantidade passa a ser a que o lote JA
# tem: o apply preserva o tamanho em vez de encolher. Em lote novo
# (sem state) nao ha o que ler e o default 1 continua valendo, que e
# o certo para o init.sh criar a primeira VM.
#
# Quem quer mudar o tamanho continua passando a variavel
# explicitamente (criar-varias.sh, quantidade-lote.sh).
# ------------------------------------------------------------

if [ -z "$TF_VAR_quantidade" ]; then

    QTD_ATUAL="$(tf_batch_size "$PROJECT" "$SUFIXO" 2>/dev/null)"

    if [[ "$QTD_ATUAL" =~ ^[0-9]+$ ]] && [ "$QTD_ATUAL" -gt 1 ]; then
        export TF_VAR_quantidade="$QTD_ATUAL"
        echo ""
        echo "ℹ️ O lote ${SUFIXO:-(padrão)} já tem $QTD_ATUAL VMs; mantendo esse tamanho."
        echo "   (para mudar: menu 5 → T, ou TF_VAR_quantidade=N $0 ...)"
    fi
fi

echo ""
echo "========================================"
echo " CRIAR INFRAESTRUTURA"
echo "========================================"
echo "Projeto : $PROJECT"
echo "Lote    : ${SUFIXO:-(padrão)}"
echo "Diretório: $TF_DIR"
echo "State   : s3://$BUCKET_NAME/$TFSTATE_KEY"
echo ""

# ------------------------------------------------------------
# Backend
# ------------------------------------------------------------

if ! grep -Rqs 'backend[[:space:]]*"s3"' "$TF_DIR"/*.tf 2>/dev/null; then

    echo ">> Configurando backend S3..."

    cat > "$TF_DIR/backend.tf" <<EOF
terraform {
  backend "s3" {}
}
EOF

fi

# ------------------------------------------------------------
# Terraform init
# ------------------------------------------------------------

echo ">> Terraform init..."

tf_init "$PROJECT" "$SUFIXO"

RC=$?

if [ "$RC" -ne 0 ]; then
    echo ""
    echo "❌ Terraform init terminou com erro."
    exit "$RC"
fi

# ------------------------------------------------------------
# Terraform apply
# ------------------------------------------------------------

echo ""
echo ">> Terraform apply..."
echo ""

tf_run_unlock "$TF_DIR" apply -auto-approve

RC=$?

echo ""

if [ "$RC" -ne 0 ]; then
    echo "❌ Terraform terminou com erro."
    echo ""
    exit "$RC"
fi

echo "✅ Infraestrutura criada/atualizada."
echo ""

# ------------------------------------------------------------
# Configuração Ansible
# ------------------------------------------------------------

AJUSTAR_SCRIPT="$TF_DIR/ajustar.sh"

echo "========================================"
echo " CONFIGURAÇÃO ANSIBLE"
echo "========================================"
echo ""

if [ -f "$AJUSTAR_SCRIPT" ]; then

    # Espera o sshd das VMs subir antes do ajustar.sh: o apply retorna
    # com a instancia "running", mas o SSH so aceita conexao depois do
    # boot. Sem isto, o scp/ansible falha com "Connection refused".
    mapfile -t VM_IPS < <(ec2_public_ips "$PROJECT" | grep -v '^[[:space:]]*$')

    if [ "${#VM_IPS[@]}" -gt 0 ]; then
        echo ">> Aguardando as VMs aceitarem SSH..."
        for VM_IP in "${VM_IPS[@]}"; do
            wait_for_ssh "$VM_IP" ||
                echo "   ⚠️ $VM_IP não respondeu SSH a tempo; seguindo mesmo assim."
        done
        echo ""
    fi

    echo ">> Executando ajustar.sh..."
    echo ""
    echo "   $AJUSTAR_SCRIPT"
    echo ""

    # Mantem o inventario fora do clone do repositorio config.
    export FIAPLAB_INVENTORY="$INVENTORY_DIR/${PROJECT}.hosts"

    mkdir -p "$INVENTORY_DIR"

    # Roda o ajustar.sh com o CWD dentro da pasta do projeto: alguns
    # ajustar.sh (ex.: vm-fiap) leem "terraform output" sem -chdir e
    # so funcionam a partir do diretorio do projeto.
    ( cd "$TF_DIR" && bash "$AJUSTAR_SCRIPT" )

    RC=$?

    if [ "$RC" -ne 0 ]; then
        echo ""
        echo "❌ Configuração Ansible terminou com erro."
        echo ""
        exit "$RC"
    fi

    echo ""
    echo "✅ Configuração Ansible concluída."

else

    echo "ℹ️ Nenhum ajustar.sh encontrado."
    echo ""
    echo "   O projeto não possui configuração Ansible automática."
    echo ""

fi

