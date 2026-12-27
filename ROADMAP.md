# Localia — Feuille de route

Analyse du 19 décembre 2026 · Version 1.4.1 · Révision `eb5078f`

**Priorité immédiate — garantir que les choix de confidentialité affichés correspondent à ce que fait le routeur.** Les deux évolutions produit à privilégier ensuite sont le benchmark sur le Mac de l’utilisateur et les profils par projet.

Les versions, charges et objectifs ci-dessous sont des propositions. Les cases indiquent les travaux à valider avant de les considérer comme terminés. Le suivi au quotidien se fait dans les [issues](https://github.com/vincentlauriat/Localia/issues).

| Version proposée | Objectif | Charge indicative |
| --- | --- | --- |
| 1.4.2 | Confidentialité et exactitude du journal | 4 à 6 jours |
| 1.5 | Diagnostic, téléchargements et performances | 2 à 3 semaines |
| 1.6 | Mesures locales et profils par projet | 3 à 5 semaines |
| 2.0 | Orchestration avancée | À estimer après les benchmarks |

## 1.4.2 — Fiabilité et confidentialité

### P1 · Confirmer les réglages appliqués par le routeur

[AppModel](Localia/AppModel.swift#L669) enregistre la préférence avant transmission. [ProxyServiceManager](Localia/ProxyServiceManager.swift#L317) journalise une erreur sans la transmettre à l’appelant. Si la désactivation échoue, l’interface peut indiquer que la capture est arrêtée alors que le routeur continue à enregistrer localement du code ou des conversations.

- [x] Faire remonter les erreurs de `push` avec `async throws`.
- [x] Distinguer les préférences demandées des réglages confirmés pour la capture et la durée de conservation. Signaler un état inconnu ou en attente.
- [x] Réessayer à la reconnexion en donnant priorité au dernier choix.
- [x] Tester un refus HTTP, un routeur indisponible et deux changements rapides. La désactivation ne doit apparaître comme confirmée qu’après acquittement.

Charge estimée de 0,5 à 1 jour.

### P1 · Empêcher la réapparition de données après effacement

Le [relais Rust](LocaliaRouter/src/relay.rs#L349) mémorise le choix de capture au début de la requête et écrit à la fin. L’[effacement SQLite](LocaliaRouter/src/store.rs#L237) supprime les lignes présentes. Une requête en cours peut donc alimenter à nouveau le journal après confirmation de l’effacement.

- [x] Définir une génération d’effacement indépendante pour le journal et les statistiques. Vérifier la génération lors de l’écriture sous la même synchronisation que l’effacement.
- [x] Invalider les données affichées, le détail sélectionné et les lectures antérieures dès confirmation.
- [x] Démarrer un flux, effacer, puis terminer le flux. Vérifier séparément journal seul, statistiques seules et les deux. Les nouvelles requêtes doivent rester comptabilisées selon les préférences.

Charge estimée de 1 jour.

### P2 · Calculer les sessions sur tout le journal conservé

[UsageModel](Localia/UsageModel.swift) reconstituait les sessions à partir des 2 000 dernières requêtes, limite que garde le [journal](Localia/Views/Dock/LogPage.swift#L110). La [page Sessions](Localia/Views/Dock/SessionsPage.swift) pouvait omettre des sessions anciennes ou sous-estimer les tokens d’une session à cheval sur la limite. Corrigé le 21 décembre 2026.

- [x] Agréger par session en SQLite indépendamment de la pagination du journal. Préciser la période couverte et les limites liées à la rétention et aux accès directs.
- [x] Tester plus de 2 000 requêtes avec une session traversant la limite, une session ancienne et des compteurs absents. Comparer les résultats aux données conservées.

Charge estimée de 1 à 2 jours.

### P2 · Unifier les statuts du journal

[LogPage](Localia/Views/Dock/LogPage.swift#L41) peut signaler une réponse 2xx interrompue sans erreur explicite que [RequestFilter](Packages/LocaliaCore/Sources/LocaliaCore/Usage/RequestFilter.swift) exclut du filtre des erreurs.

- [x] Centraliser la classification dans `RequestRecord` avec `RequestOutcome` et les cas `success`, `cancelled`, `interrupted`, `failed`.
- [x] Vérifier que couleur, libellé et filtre concordent pour chaque cas, notamment les annulations volontaires.

Charge estimée de quelques heures.

### P2 · Écarter les lectures périmées

Les lectures détachées de [UsageModel.refresh](Localia/UsageModel.swift#L52) pouvaient terminer dans le désordre : une ancienne lecture remplaçait des données ou une erreur plus récentes. Reproduit le 21 décembre 2026, puis corrigé.

- [x] Simuler deux lectures dont la première termine en dernier, puis une lecture annulée pendant un effacement.
- [x] Protéger la publication des données et des erreurs en numérotant les rafraîchissements.

## 1.5 — Expérience utilisateur et performances

### Diagnostic et installation initiale

- [ ] Afficher l’état du routeur, des ports, des permissions, du shell, des moteurs, du modèle chargé, de l’agent, du contexte et de l’espace disque. ([#49](https://github.com/vincentlauriat/Localia/issues/49))
- [ ] Proposer des réparations sélectionnables et vérifier leur résultat. Exclure par défaut conversations, secrets et chemins personnels de l’export. ([#50](https://github.com/vincentlauriat/Localia/issues/50))
- [ ] Tester la première installation, son annulation et sa reprise après panne réseau ou manque d’espace. Indiquer l’étape à reprendre. ([#51](https://github.com/vincentlauriat/Localia/issues/51))

### Téléchargements

- [ ] Ajouter une file à concurrence limitée, la vitesse, le temps restant et un contrôle préalable de l’espace libre. ([#52](https://github.com/vincentlauriat/Localia/issues/52))
- [ ] Permettre pause et reprise, y compris après redémarrage, lorsque la source le permet. Vérifier l’intégrité avant installation. ([#53](https://github.com/vincentlauriat/Localia/issues/53))
- [ ] Identifier les téléchargements incomplets et les fichiers volumineux inutilisés. Présenter les fichiers avant nettoyage. ([#54](https://github.com/vincentlauriat/Localia/issues/54))

### Architecture et maintenabilité

Conserver SwiftUI, LocaliaCore et le routeur Rust. Réduire progressivement les responsabilités de [AppModel](Localia/AppModel.swift), qui regroupe notamment recommandations, recherche Hugging Face, moteurs, sessions, mode local, réseau et installation.

- [ ] Extraire d’abord `DownloadManager` et `RoutingManager` avec des tests préservant les comportements actuels. ([#55](https://github.com/vincentlauriat/Localia/issues/55))
- [ ] Séparer ensuite les autres responsabilités à mesure que les fonctionnalités évoluent. ([#56](https://github.com/vincentlauriat/Localia/issues/56))

| Composant cible | Responsabilité |
| --- | --- |
| AppModel | État global et coordination |
| EngineManager | Installation, mise à jour et cycle de vie des moteurs |
| ModelManager | Catalogue, recherche, recommandations et sélection |
| DownloadManager | File, progression, annulation et reprise |
| SessionManager | Lancement et surveillance |
| RoutingManager | Proxy, configuration et basculement |
| OnboardingManager | Première installation |
| UsageModel | Statistiques et historique |

| Fichier à la révision analysée | Lignes | Travail proposé |
| --- | ---: | --- |
| AppModel.swift | 2 028 | Extraire les responsabilités métier |
| ModelsWindow.swift | 1 312 | Isoler les composants et leurs états |
| MenuBarPanel.swift | 705 | Séparer présentation et orchestration |
| MLXEngine.swift | 617 | Isoler installation et cycle de vie |
| ShellShim.swift | 558 | Préserver les tests de compatibilité shell |

### Mesures et optimisation

[UsageModel](Localia/UsageModel.swift) prévoit une lecture toutes les cinq secondes lorsque le rafraîchissement automatique est actif. Mesurer le coût avec la fenêtre ouverte puis masquée, avec et sans session, avant de modifier les fréquences.

- [ ] Établir une référence reproductible avec matériel, version de macOS, moteur, modèle et taille du journal. ([#57](https://github.com/vincentlauriat/Localia/issues/57))
- [ ] Évaluer les lectures incrémentales, la pagination SQLite et l’agrégation SQL des sessions. ([#58](https://github.com/vincentlauriat/Localia/issues/58))
- [ ] Adapter la surveillance à l’activité des moteurs et suspendre les calculs visuels inutiles lorsque la fenêtre est masquée. ([#59](https://github.com/vincentlauriat/Localia/issues/59))
- [ ] Mesurer l’intérêt d’un cache Hugging Face et de l’annulation des recherches obsolètes. ([#60](https://github.com/vincentlauriat/Localia/issues/60))

| Indicateur | Cible proposée, à mesurer |
| --- | ---: |
| CPU de Localia au repos, hors moteurs | < 0,5 % |
| Mémoire de Localia au repos, hors moteurs | < 100 Mo |
| Ouverture du panneau | < 150 ms |
| Surcharge du proxy hors inférence | < 10 ms |
| Détection d’une panne moteur | < 5 s |

### Qualité et distribution

- [ ] **Haute priorité** — verrouiller les dépendances Python de MLX avec leurs empreintes, tester la saturation mémoire Metal et valider les appels d’outils Codex et OpenCode sur moteurs réels. ([#61](https://github.com/vincentlauriat/Localia/issues/61), [#62](https://github.com/vincentlauriat/Localia/issues/62), [#63](https://github.com/vincentlauriat/Localia/issues/63))
- [x] Lancer les tests Swift, Rust et Xcode en intégration continue ([#48](https://github.com/vincentlauriat/Localia/pull/48)).
- [ ] **Priorité moyenne** — tester les migrations SQLite, les mises à jour interrompues et la récupération. ([#64](https://github.com/vincentlauriat/Localia/issues/64))
- [x] **Entretien** — ranger les images de l’app dans `images/` ([#42](https://github.com/vincentlauriat/Localia/pull/42)) et organiser le suivi dans les issues.

## 1.6 — Recommandations personnalisées

### Benchmark sur le Mac de l’utilisateur

- [ ] Compléter les estimations llmfit par des mesures locales par couple modèle et moteur. Conserver les résultats sur le Mac. ([#65](https://github.com/vincentlauriat/Localia/issues/65))
- [ ] Mesurer délai du premier token, tokens par seconde, mémoire et stabilité en contexte long. ([#65](https://github.com/vincentlauriat/Localia/issues/65))
- [ ] Évaluer compréhension du code, appels d’outils et modifications multifichiers sur des projets de test isolés. ([#65](https://github.com/vincentlauriat/Localia/issues/65))
- [ ] Montrer les compromis et expliquer le modèle recommandé pour chaque usage. Distinguer les estimations des mesures. ([#65](https://github.com/vincentlauriat/Localia/issues/65))

Exemple fictif d’affichage pour un Mac M5 avec 24 Go, sans valeur de benchmark réel.

| Modèle | Débit | Mémoire | Code sur 5 | Outils sur 5 |
| --- | ---: | ---: | ---: | ---: |
| A | 31 tokens/s | 5 Go | 3 | 3 |
| B | 19 tokens/s | 9 Go | 4 | 4 |
| C | 11 tokens/s | 14 Go | 5 | 5 |

Dans cet exemple, B offre un compromis pour le développement si l’utilisateur souhaite conserver de la mémoire pour son éditeur.

### Profils par projet

- [ ] Mémoriser dossier, agent, modèle, moteur et contexte dans l’application. Proposer un export facultatif dans le projet. ([#66](https://github.com/vincentlauriat/Localia/issues/66))
- [ ] Préparer le moteur à l’ouverture et signaler un modèle absent ou un contexte incompatible. ([#66](https://github.com/vincentlauriat/Localia/issues/66))

| Exemple de dossier | Agent | Modèle | Contexte |
| --- | --- | --- | ---: |
| Localia | Claude Code | A | 64K |
| Application iOS | Codex | B | 32K |
| Scripts Python | Pi | C | 16K |

### Mode adaptatif et tableau de bord

- [ ] Proposer Économie, Équilibré et Performance selon la pression mémoire, les autres applications, la batterie, l’état thermique, les modèles chargés et la tâche. ([#67](https://github.com/vincentlauriat/Localia/issues/67))
- [ ] Préserver le choix explicite de l’utilisateur pour tout passage au cloud. ([#67](https://github.com/vincentlauriat/Localia/issues/67))
- [ ] Comparer sur 7, 30 et 90 jours les tokens locaux, le délai du premier token, le débit par modèle et moteur, les erreurs par agent et les basculements. Vérifier que les agrégats conservés couvrent ces indicateurs. ([#68](https://github.com/vincentlauriat/Localia/issues/68))
- [ ] Afficher une estimation du coût cloud équivalent avec tarifs configurables et hypothèses visibles. ([#68](https://github.com/vincentlauriat/Localia/issues/68))

## 2.0 — Orchestration avancée

- [ ] Sélectionner le modèle selon la tâche et les résultats des benchmarks. ([#69](https://github.com/vincentlauriat/Localia/issues/69))
- [ ] Gérer automatiquement la mémoire et le routage entre modèles en respectant les profils et les choix de confidentialité. ([#69](https://github.com/vincentlauriat/Localia/issues/69))
- [ ] Documenter une API locale pour les applications tierces et étudier les intégrations aux environnements de développement. ([#69](https://github.com/vincentlauriat/Localia/issues/69))

**Orientation produit** — aider l’utilisateur à choisir, configurer et optimiser l’IA locale adaptée à son Mac et à son travail. Privilégier la simplicité, la liberté de choisir moteurs et agents, et la maîtrise des données. Reporter une interface de chat dédiée, un moteur d’inférence maison et une plateforme multi-agents complète.

## État initial et limites de l’analyse

La séparation entre l’application, LocaliaCore et le routeur facilite les tests. Les interfaces injectables et les modes simple et avancé constituent de bons points d’appui. Les principaux risques concernent la synchronisation du proxy, la concentration du code dans AppModel et la validation sur les moteurs réels.

| Suite exécutée | Réussis | Échecs | Ignorés |
| --- | ---: | ---: | ---: |
| Swift LocaliaCore | 390 | 0 | 4 |
| Rust LocaliaRouter | 191 | 0 | 0 |
| **Total** | **581** | **0** | **4** |

Les quatre tests ignorés couvrent Ollama, llama.cpp, MLX et les appels d’outils Claude Code avec llama.cpp. Les tests Xcode de l’application graphique et les benchmarks en charge n’ont pas été exécutés. Les scénarios de correction proviennent de la lecture du code et restent à reproduire par des tests ciblés.

Commandes de référence depuis la racine du dépôt, avec accès au cache Swift et à la boucle locale pour les tests réseau.

```sh
swift test --package-path Packages/LocaliaCore --disable-automatic-resolution
(cd LocaliaRouter && cargo test --locked --offline)
```
