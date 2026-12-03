# cloudshell

Ambiente FIAP LAB para o AWS CloudShell: prepara Terraform + Ansible e
cria a VM (code-server) a partir do repositório
[tonanuvem/config](https://github.com/tonanuvem/config).

## Uso

```bash
bash init.sh      # prepara o ambiente e cria a ubuntu-vm
~/fiaplab.sh      # menu: ligar, suspender, conectar, ansible, destruir...
```

## VS Code no navegador (vscode.dev)

Para redes que bloqueiam o acesso direto à VM (`http://IP:8099`), a
opção **7) VS Code no navegador** do menu liga um *VS Code Tunnel* na
própria VM. O aluno abre `https://vscode.dev/tunnel/fiaplab-nomesobrenome/home/ubuntu`
e usa o VS Code oficial rodando na VM: arquivos, terminal e Docker.

- Na primeira vez, o menu pede o nome e sobrenome e faz o login no GitHub
  (código em `github.com/login/device`). Depois, só mostra o endereço.
- O túnel é um serviço do systemd na VM: sobe sozinho quando a VM liga e
  o endereço não muda com o IP.
- Quem faz o trabalho é o [`vscode.sh`](https://github.com/tonanuvem/config/blob/main/vscode.sh)
  do repo config, rodado na VM. No terminal da VM: `bash vscode.sh`
  (ou `status`, `nome`, `desativar`).
- O nome do túnel fica em `~/.fiap_vscode_nome` na VM. O menu guarda uma
  cópia em `~/.fiaplab` só para o cabeçalho.
- O nome fica registrado na conta do GitHub. Antes de destruir, refazer
  ou reduzir VMs (e na limpeza geral), o menu cancela esse registro em
  cada VM ligada, e o nome pode ser reusado na VM nova. VM desligada não
  dá para liberar: o nome fica preso por cerca de um dia, e a opção 7
  sugere uma variação (`fiaplab-nomesobrenome2`) se o nome estiver em uso.

## Estrutura

| Arquivo            | Papel |
|--------------------|-------|
| `init.sh`          | Bootstrap: clona o config, instala os comandos, prepara credenciais/Terraform/Ansible e cria a VM. |
| `comandos.sh`      | Instala o lançador `~/fiaplab.sh` (aponta para `bin/fiaplab.sh`). |
| `bin/`             | Comandos reais, executados a partir daqui (sem cópias no `$HOME`). **Edite aqui.** |
| `bin/vscode.sh`    | Opção 7 do menu: roda o `vscode.sh` do config na VM escolhida, por SSH. |
| `bin/fiaplab.lib.sh` | Biblioteca comum: credenciais, account id, `/tmp`, Terraform, Ansible. Carregada direto do `bin/`. |
| `credenciais.sh`   | Gera `~/.aws/credentials` avulso (uso manual). |
| `remove.sh`        | Destrói a infraestrutura e limpa o ambiente. |

Para alterar um comando (`fiaplab.sh`, `criar.sh`, etc.), edite o
arquivo em `bin/` — a mudança já vale na próxima execução, sem
reinstalar. O `$HOME` guarda apenas o lançador `~/fiaplab.sh`.

> **Clone em local persistente.** O CloudShell só preserva o `$HOME`
> entre sessões. Clone este repositório sob o `$HOME` (ex.:
> `~/cloudshell`) para que `bin/` sobreviva à troca de sessão.
