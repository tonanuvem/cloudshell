#!/bin/bash

# ============================================================
# VS CODE NO NAVEGADOR (vscode.dev) - opcao 7 do menu
#
# Alternativa ao code-server em http://IP:8099 para redes que
# bloqueiam o IP da AWS. Quem faz o trabalho e o vscode.sh do repo
# config, rodado NA VM por SSH (o mesmo que o aluno pode rodar com
# "bash vscode.sh" no terminal da VM):
#
#   - instala o VS Code CLI, se faltar
#   - pergunta o nome e sobrenome -> tunel fiaplab-nomesobrenome
#   - login no GitHub (codigo em github.com/login/device)
#   - servico do systemd + linger: o tunel sobe sozinho a cada boot
#
# O SSH so fica aberto durante o login; o tunel em si e um servico na
# VM e nao depende desta sessao. O endereco nao depende do IP.
#
# Uso: vscode.sh            (escolhe a VM se houver mais de uma)
# ============================================================

BIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

source "$BIN_DIR/fiaplab.lib.sh"

KEY="$ENV_DIR/labsuser.pem"
SSH_USER="${FIAPLAB_SSH_USER:-ubuntu}"
SSH_OPTS=(-o LogLevel=error -o StrictHostKeyChecking=no
          -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -i "$KEY")

echo ""
echo "========================================"
echo " VS CODE NO NAVEGADOR (vscode.dev)"
echo "========================================"

if [ ! -f "$KEY" ]; then
    echo "❌ Chave SSH não encontrada: $KEY"
    exit 1
fi

vm_pick "VS Code em" running "" || exit 1

NAME="${VM_PICK_NAMES[0]}"
IP="${VM_PICK_IPS[0]}"

if [ -z "$IP" ] || [ "$IP" = "None" ]; then
    echo "❌ A VM $NAME ainda não tem IP público. Aguarde e tente de novo."
    exit 1
fi

if ! ssh -o BatchMode=yes "${SSH_OPTS[@]}" "$SSH_USER@$IP" true 2>/dev/null </dev/null; then
    echo "❌ Não foi possível entrar por SSH em $NAME ($IP)."
    echo "   Se a VM acabou de ligar, aguarde um minuto e tente de novo."
    exit 1
fi

# Ja ativado: mostra o endereco e oferece trocar o nome ou desativar.
ARG=""
ATUAL="$(vscode_cache_get "$NAME")"

if [ -n "$ATUAL" ]; then
    echo ""
    echo "Túnel de $NAME: $ATUAL"
    echo ""
    echo "      ${C_URL}$(vscode_link "$ATUAL")${C_OFF}"
    echo ""
    echo " ENTER) Conferir / reativar"
    echo " N)     Trocar o nome do túnel"
    echo " D)     Desativar o túnel (libera o nome)"
    echo " C)     Cancelar"
    echo ""
    read -rp "Escolha [ENTER/N/D/C]: " OP
    case "$OP" in
        "")    ARG="" ;;
        [Nn])  ARG="nome" ;;
        [Dd])  ARG="desativar" ;;
        *)     echo "Cancelado."; exit 0 ;;
    esac
fi

# -t: o login no GitHub mostra um codigo e espera o aluno; o vscode.sh
# le as respostas do /dev/tty, entao o "curl | bash" funciona.
ssh -t "${SSH_OPTS[@]}" "$SSH_USER@$IP" \
    "curl -fsSL '$VSCODE_SH_URL' | bash -s -- $ARG"
RC=$?

# A VM e a fonte da verdade: relê o nome (vazio se desativado).
N=$(ssh -o BatchMode=yes "${SSH_OPTS[@]}" "$SSH_USER@$IP" \
        "$VSCODE_REMOTE_NOME" 2>/dev/null </dev/null) || N=""
vscode_cache_set "$NAME" "$N"

if [ "$RC" -ne 0 ]; then
    echo ""
    echo "⚠️ Não terminou. Para fazer pelo terminal da VM:"
    echo "   3) Conectar via SSH, e então:"
    echo ""
    echo "      curl -fsSL $VSCODE_SH_URL | bash"
    echo ""
    echo "   Ver o serviço:  code tunnel service log"
fi

exit "$RC"
