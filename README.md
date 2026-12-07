# devbox

Container Ubuntu 26.04 persistente (Podman rootless) pensado para rodar agentes de IA com terminal livre. Entrega a integração de desenvolvimento de um Distrobox (GUI, áudio, GPU, hotplug USB e `localhost` funcionando nos dois sentidos), mas sem montar seu `$HOME` nem expor sockets sensíveis do host (D-Bus, ssh-agent, X11 do host, etc.).

## Requisitos

- `podman` (rootless) e `passt` (`pasta`)
- Opcional para apps X11: `xwayland-satellite` (no Wayland) ou `xserver-xephyr` + `xauth` (no X11)

## Instalação

```bash
chmod +x devbox
./devbox install
```

Copia o script para `~/.local/bin/devbox` e configura autocomplete (bash/zsh/fish). Para remover o comando: `devbox uninstall`.

## Uso

```bash
# criar sem compartilhar pastas do host
devbox create

# criar compartilhando diretórios específicos (montados no mesmo caminho)
devbox create --shared-dirs ~/projetos/app1 ~/projetos/app2

# entrar no container (ou rodar um comando direto)
devbox enter
devbox enter ls -la

# remover o container (tudo fora de --shared-dirs é perdido)
devbox rm
```

## Notas

- Não rode com `sudo` — o isolamento de dispositivos depende de Podman rootless.
- Portas em `localhost` são encaminhadas automaticamente nos dois sentidos (host ↔ container). Em versões antigas do `passt`, pode ser preciso subir dev servers em `0.0.0.0`.
- Se você rodar `devbox enter` de dentro de uma pasta em `--shared-dirs`, a sessão já abre nela.