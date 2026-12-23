# AgentKit

> [English version](README.md)

La ligne de commande locale et le serveur MCP partagés par mes apps Mac : les dossiers `Agent/` de Thimble et de BenchLog ainsi que le modèle de `claude-tools`. Le binaire de l’app sert lui-même de ligne de commande ; chaque commande passe par un socket Unix que seul cet utilisateur peut ouvrir (mode `0600`, jamais de port réseau) et s’exécute dans l’app, sur le fil principal, comme un bouton de sa fenêtre.

- **AgentCommand** et **AgentArgs** : une action `"<nom> <verbe>"` avec ses paramètres, son exemple, son caractère destructif (qui demande `--yes`) et son délai maximal (`timeout:`, 30 s par défaut, `0` sans limite). La ligne de commande, `help`, `help --json` et les outils MCP lisent la même liste.
- **AgentApp**, **AgentRouter** et **AgentSocket** : `runIfRequested()` gère la ligne de commande, `serveMCP()` expose le serveur MCP, le routeur applique le contrôle d’accès (`gate`) et l’enrobage (`around`), et le socket vérifie l’identifiant utilisateur de l’appelant.
- **Validation et outils MCP** : `JSON.encode` et `validate(_:for:)` refusent les valeurs invalides par leur nom. Les outils MCP remplacent les espaces par `_` et les traits de soulignement par `__` (`items mark_done` devient `items_mark__done`).
- **Codes de sortie** : `0` ok, `1` erreur (y compris `timeout`), `2` usage, `3` introuvable, `4` app fermée, `5` accès désactivé, `6` verrouillé.

macOS 14 ou plus récent. Sans SwiftUI.

## L’ajouter à une app

```swift
.package(url: "https://github.com/matguitarist/AgentKit", from: "0.3.0"),
// dans la cible de l’app :
.product(name: "AgentKit", package: "AgentKit"),
```

Consultez la [version anglaise](README.md) pour les exemples complets d’intégration et d’enregistrement MCP.

## Tests

`swift test` : analyse des arguments, aide et schémas, contrôle d’accès, messages MCP et socket réel dans `/tmp`.

## Licence

MIT
