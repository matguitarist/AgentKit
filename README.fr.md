# AgentKit

> [English](README.md)

La ligne de commande locale et le serveur MCP de mes apps Mac, réunis : les dossiers `Agent/` de Thimble et de BenchLog
et le modèle de `claude-tools`. Le binaire de l’app est sa ligne de commande ; une commande passe par un socket Unix
que seul cet utilisateur peut ouvrir, jamais un port réseau, et s’exécute dans l’app, sur le fil principal, comme un
bouton de sa fenêtre.

macOS 14 ou plus récent. Sans SwiftUI.

## Licence

MIT
