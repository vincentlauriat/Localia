# Architecture

Version 1.4.3. Version anglaise, qui fait foi : [ARCHITECTURE_EN.md](ARCHITECTURE_EN.md).

Les schémas sont des fichiers SVG dans [`docs/diagrams/fr`](docs/diagrams/fr), dessinés avec Archify à partir du code au commit `a9e1242`. Un clic les ouvre en grand.

## Vue d'ensemble

Localia, c'est trois blocs de code : une app SwiftUI, une bibliothèque Swift sans interface (`LocaliaCore`) et un routeur Rust lancé comme agent launchd. Les outils de code ne connaissent que le routeur ; le routeur connaît les moteurs.

<a href="docs/diagrams/fr/architecture.svg"><img src="docs/diagrams/fr/architecture.svg" alt="Localia 1.4.3 : vue d'ensemble"></a>

**Ce que voit l'outil**

- Un seul modèle, « localia », sur /s/&lt;session>/auto
- Trois formats : Anthropic, Responses (Codex), Chat Completions
- Passthrough si le moteur parle le format ; traduction pour MLX et pour un flux ouvert pendant un chargement

**Repli automatique**

- Le routeur choisit le modèle actif ou un équivalent sur un autre moteur
- Moteur arrêté : bascule vers un équivalent dont le contexte suffit
- Jusqu'à 90 s d'attente si le modèle principal se charge, avec des keepalives

**Non dessiné**

- L'app installe, démarre et charge les moteurs, et lit usage.sqlite
- Elle envoie la config avec un jeton et relit la route toutes les 10 s
- À l'arrêt, le routeur laisse 15 s aux requêtes en cours avant de les couper

## Une requête, avec repli

Claude Code demande le modèle `localia`. Ollama est arrêté : le routeur envoie le même corps au même modèle sur llama.cpp. Le routeur ne démarre jamais un moteur lui-même.

<a href="docs/diagrams/fr/sequence.svg"><img src="docs/diagrams/fr/sequence.svg" alt="Une requête Claude Code avec repli (Ollama arrêté → llama.cpp)"></a>

**Pour l'outil, rien ne change**

- Claude Code parle toujours au même modèle « localia »
- Le relais met le vrai nom du modèle à l'aller et remet « localia » au retour
- MLX serait traduit vers Chat Completions au lieu d’un passthrough

**Si la décision traîne**

- Un modèle principal en chargement peut retenir la décision jusqu'à 90 s
- Au-delà du délai de keepalive, le relais ouvre déjà le flux et envoie des ping
- Un moteur qui refuse la connexion est marqué arrêté, puis la décision est refaite

**Ce qui est compté**

- Une ligne par requête, écrite à la fin du flux ou à l'annulation
- routed_to et reason alimentent la colonne Itinéraire du Journal
- La vitesse de décodage nourrit l'état « lent » du routeur

## État de la route

Le routeur tient un seul état pour toute la route. L'icône de la barre de menus en découle.

<a href="docs/diagrams/fr/lifecycle.svg"><img src="docs/diagrams/fr/lifecycle.svg" alt="État de la route mesuré par le routeur"></a>

**Comment l'état est mesuré**

- Chaque requête refait le choix et le mémorise
- Le moniteur sonde le principal, et le moteur de repli, toutes les 5 s et après chaque config
- /localia/health renvoie l'état en cache, sans sonder
- Vider le modèle actif ramène au repos depuis tout état

**Signaux à côté de l'état**

- speed : unknown, ok ou slow (moins de 6 tok/s trois fois de suite, réponses de 20 tokens et plus)
- engineFailure : un flux est mort après un 200, effacé au prochain succès de ce moteur

**Ce que montre la barre de menus**

- L'app lit la route toutes les 10 s tant que le mode local est actif
- Repli ou flux coupé : pastille orange
- Panne, routeur muet ou service indisponible : pastille rouge

## Données d'usage

Chaque requête laisse une ligne de mesures. Le contenu des échanges n'est enregistré que si l'utilisateur active cette option.

<a href="docs/diagrams/fr/dataflow.svg"><img src="docs/diagrams/fr/dataflow.svg" alt="Données d'usage : de la requête aux pages de l'app"></a>

**Lecture**

- L'app ouvre la base en lecture seule et relit toutes les 5 s
- Usage : 90 jours de cumuls ; Journal : les 2 000 requêtes les plus récentes
- Sessions : regroupées par SQLite sur tout le journal conservé
- La Vue d'ensemble lit aussi daily

**Contenu des échanges**

- content reste vide sauf si l'option d'enregistrement est activée
- Chaque corps est tronqué à 2 Mio
- Couper l'enregistrement vaut aussi pour les requêtes en cours

**Durée de vie**

- requests et content : de 1 à 90 jours, 7 par défaut
- daily : 365 jours ; purge au démarrage puis toutes les heures
- « Effacer » passe par le routeur, seul à écrire

## Base de données

`~/Library/Application Support/Localia/proxy/usage.sqlite`. Le routeur est seul à écrire ; l'app l'ouvre en lecture seule.

<a href="docs/diagrams/fr/erd.svg"><img src="docs/diagrams/fr/erd.svg" alt="usage.sqlite (schéma v2 du routeur)"></a>

**Journal**

- Une ligne requests par requête, gardée de 1 à 90 jours
- content n'existe que si l'enregistrement du contenu est activé
- Le lien content → requests est applicatif : pas de contrainte FOREIGN KEY en SQL

**Agrégats**

- daily cumule par jour, moteur, modèle, outil et dossier, gardé un an
- `timed_*` ne compte que les réponses mesurables : la vitesse moyenne en sort

**Migration v1 → v2**

- Colonnes ajoutées une à une si absentes, puis PRAGMA user_version = 2
- routed_to et reason sont vides pour les lignes écrites par la 1.3
- L'app Swift lit les deux versions

## Moteurs

Chaque moteur est un type Swift derrière le même protocole `Engine`. Quand un modèle est installé sur plusieurs moteurs, l'ordre est llama.cpp, MLX, puis Ollama.

<a href="docs/diagrams/fr/class.svg"><img src="docs/diagrams/fr/class.svg" alt="Les moteurs de Localia : types Swift"></a>

**Ajouter un moteur**

- L'app et le registre ne connaissent que le protocole Engine
- Un nouveau moteur est un type de plus et un cas de EngineID

**MLX, cas à part**

- Seul moteur que l’app relance quand le routeur signale une génération morte
- Il déclare aussi Engine directement ; le lien passe ici par FailureRestarting

**Non montré**

- Méthodes choisies : Engine en déclare 14, plus 2 propriétés
- Les types outils (Claude Code, Codex, OpenCode, Pi) suivent le même principe avec CodingTool

## Dépôt

Les principaux dossiers et fichiers.

<a href="docs/diagrams/fr/tree.svg"><img src="docs/diagrams/fr/tree.svg" alt="Le dépôt Localia" width="560"></a>

**Trois blocs de code**

- App Swift, bibliothèque Swift LocaliaCore, routeur Rust
- Le binaire Rust est copié dans l'app sous le nom LocaliaProxyService

**Sélection**

- Autres dossiers de LocaliaCore : Download, Hardware, Health, Launch, Models, Proxy, Settings, Support
- Non montrés : tests, Design, ressources et fichiers Rust secondaires

## Publication

`Scripts/release.sh` s'arrête au premier contrôle en échec. Il ne crée jamais de tag, ne pousse rien et ne publie rien.

<a href="docs/diagrams/fr/workflow.svg"><img src="docs/diagrams/fr/workflow.svg" alt="Publier une version de Localia : release.sh, puis l'étape manuelle"></a>

**Ce qui bloque**

- Une version distribuable part de main, avec un BUILD_NUMBER explicite
- Identifiants Apple refusés : arrêt avant la compilation
- Seul « Accepted » sur ce DMG-ci débloque la suite

**Ordre des signatures**

- Du plus profond au plus externe : llmfit, routeur, Sparkle, puis app
- Le routeur garde l'identifiant LocaliaProxyService d'une version à l'autre

**Après le script**

- L'appcast est écrit dans release/ si SPARKLE_ACCOUNT est défini
- Tag, release GitHub et appcast du dépôt restent une étape séparée

## Deux outils sur un seul moteur

Mesuré le 23 novembre 2026 : OpenCode et Claude Code en même temps sur llama.cpp.

<a href="docs/diagrams/fr/waterfall.svg"><img src="docs/diagrams/fr/waterfall.svg" alt="Deux outils en même temps sur llama.cpp (23 novembre 2026)"></a>

**Ce que montre la mesure**

- Claude Code, requête 1 : 144,6 s pendant que les requêtes OpenCode étaient ouvertes
- Requête 2, un peu plus courte, une fois OpenCode terminé : 10,5 s
- L'attente du moteur partagé est l'explication probable, pas une mesure

**Origine des durées**

- Table requests du journal local ; modèle Qwen3.5-4B Q4_K_M
- Les deux lignes « session » sont des enveloppes calculées
- La version de l'app n'est pas enregistrée dans la base

## Versions

De la première version à la 1.4.3.

<a href="docs/diagrams/fr/timeline.svg"><img src="docs/diagrams/fr/timeline.svg" alt="Localia : de la 1.0.0 à la 1.4.3, du 10 novembre au 22 décembre 2026"></a>

**D'où viennent les dates**

- Versions : date du tag Git ; fusions : date du commit sur main
- La date de l'appcast s'en écarte de quelques minutes à un peu plus d'un jour

**Rythme**

- Onze versions du 10 novembre au 22 décembre 2026
- La 1.4.0 regroupe trois chantiers fusionnés du 17 au 20 novembre

## Sécurité

- Le routeur n'écoute que sur `127.0.0.1` et refuse toute requête qui porte un en-tête `Origin` ou dont le `Host` n'est pas local.
- Ses commandes d'administration (config, effacement) demandent un jeton.
- Les téléchargements des moteurs sont vérifiés par SHA-256 avant installation.
- L'app et le routeur sont signés avec un Developer ID et notarisés par Apple.
