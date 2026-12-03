#!/bin/bash

# Localiza o proprio diretorio (bin/) para achar a lib e os
# scripts irmaos, sem depender de copias no $HOME.
BIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

source "$BIN_DIR/fiaplab.lib.sh"

PROJECT="$1"
SUFIXO="$2"   # opcional: nome do lote (state proprio)

if [ -z "$PROJECT" ]; then
    echo "Uso: ~/destruir.sh <projeto> [sufixo]"
    exit 1
fi

TF_DIR="$CONFIG_DIR/$PROJECT"

if [ ! -d "$TF_DIR" ]; then
    echo "❌ Projeto não encontrado:"
    echo "   $TF_DIR"
    exit 1
fi

# Credencial renovada agora, nao no boot do init.sh.
# Garante Terraform instalado, para o script funcionar rodado
# direto -- e nao so pelo menu.
prepare_tools_tf || exit 1

aws_require || exit 1

if ! get_account_id; then
    echo "❌ Não foi possível identificar a conta AWS."
    exit 1
fi

TFSTATE_KEY="$(tf_state_key "$PROJECT" "$SUFIXO")"

echo ""
echo "========================================"
echo " DESTRUIR INFRAESTRUTURA"
echo "========================================"
echo "Projeto : $PROJECT"
echo "Lote    : ${SUFIXO:-(padrão)}"
echo "State   : s3://$BUCKET_NAME/$TFSTATE_KEY"
echo ""

if ! grep -Rqs 'backend[[:space:]]*"s3"' "$TF_DIR"/*.tf 2>/dev/null; then

    cat > "$TF_DIR/backend.tf" <<EOF
terraform {
  backend "s3" {}
}
EOF

fi

echo ">> Terraform init..."

tf_init "$PROJECT" "$SUFIXO"

RC=$?

if [ "$RC" -ne 0 ]; then
    echo ""
    echo "❌ Terraform init terminou com erro."
    exit "$RC"
fi

# Antes de destruir, libera o nome do tunel do vscode.dev de cada VM
# (senao fica preso na conta do GitHub por cerca de um dia).
mapfile -t IDS_VM < <(tf_instance_ids "$PROJECT" | grep -v '^[[:space:]]*$')
echo ""
[ "${#IDS_VM[@]}" -gt 0 ] && vscode_liberar_com_titulo vscode_liberar_ids "${IDS_VM[@]}"

echo ">> Terraform destroy..."
echo ""

tf_run_unlock "$TF_DIR" destroy -auto-approve

RC=$?

echo ""

if [ "$RC" -eq 0 ]; then
    echo "✅ Infraestrutura destruída."
else
    echo "❌ Terraform terminou com erro."
fi

exit "$RC"
