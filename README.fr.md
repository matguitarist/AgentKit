# AgentKit

> [English](README.md)

La ligne de commande locale et le serveur MCP de mes apps Mac, réunis : les dossiers `Agent/` de Thimble et de BenchLog
et le modèle de `claude-tools`. Le binaire de l’app est sa ligne de commande ; une commande passe par un socket Unix
que seul cet utilisateur peut ouvrir, jamais un port réseau, et s’exécute dans l’app, sur le fil principal, comme un
bouton de sa fenêtre.

Une commande lente indique combien de temps l’attendre (`timeout:`, 30 s par défaut, 0 sans limite) ; passé ce délai,
la ligne de commande et MCP répondent par une erreur `timeout`. Les outils MCP portent le nom des commandes, avec `_`
pour les espaces et `__` pour un trait de soulignement : `items mark_done` devient `items_mark__done`.

macOS 14 ou plus récent. Sans SwiftUI.

## Licence

MIT
