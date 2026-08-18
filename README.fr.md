# fakedrive.sh — détecter les disques à fausse capacité et récupérer l'espace réel

Un script Bash pour Linux qui mesure la **capacité réelle** d'une clé USB ou d'un
« SSD portable » suspect, puis reformate le périphérique à sa taille honnête.

Conçu après avoir analysé un boîtier vendu comme « M.2 SSD 16 To » qui ne
contenait en réalité que 58 Gio de mémoire.

---

## Le problème

Les disques contrefaits embarquent un contrôleur reprogrammé pour **mentir au
système d'exploitation** sur sa capacité. Windows comme Linux affichent
fidèlement 16 To, la copie de fichiers ne renvoie aucune erreur, et tout semble
normal.

En réalité, au-delà de la capacité physique, deux comportements sont possibles :

- **Rebouclage** : les écritures reviennent au début du disque et écrasent
  silencieusement les données déjà présentes.
- **Trou noir** : les écritures sont acquittées puis jetées. À la relecture, on
  ne récupère que des zéros.

Dans les deux cas, la perte n'est découverte qu'au moment de rouvrir les
fichiers — souvent des mois plus tard.

---

## Prérequis

```bash
sudo dnf install f3 bc util-linux e2fsprogs dosfstools    # Fedora / RHEL
sudo apt install f3 bc util-linux e2fsprogs dosfstools    # Debian / Ubuntu
```

Le paquet `f3` n'est nécessaire que pour la commande `verify`.

## Installation

```bash
chmod +x fakedrive.sh
sudo install -m 755 fakedrive.sh /usr/local/bin/fakedrive
```

---

## Utilisation rapide

```bash
# 1. Repérer le disque
fakedrive list

# 2. Mesurer + reformater (avec confirmation à chaque étape destructive)
sudo fakedrive auto /dev/disk/by-id/usb-SSD_SSD-0:0

# 3. Monter
sudo mkdir -p /mnt/usb
sudo mount /dev/disk/by-id/usb-SSD_SSD-0:0 /mnt/usb

# 4. Valider toute la surface (long, mais c'est la preuve définitive)
sudo fakedrive verify /mnt/usb
```

---

## Identifier le disque : n'utilisez pas `/dev/sdX`

C'est le piège classique. `/dev/sdb` peut devenir `/dev/sdc` après un simple
débranchement/rebranchement, ou si une autre clé est insérée entre-temps. Sur une
opération destructive, se tromper de cible signifie effacer le mauvais disque.

Le script accepte donc trois formes, et affiche systématiquement le chemin
stable :

| Forme | Exemple | Stable ? |
|---|---|---|
| Nœud direct | `/dev/sdb` | ✗ change au rebranchement |
| Chemin `by-id` | `/dev/disk/by-id/usb-SSD_SSD-0:0` | ✓ lié au modèle/série |
| Fragment | `SSD_SSD` ou un bout de numéro de série | ✓ recherché dans `by-id` |

`fakedrive list` affiche la colonne « STABLE PATH » — c'est cette valeur qu'il
faut copier. Si un fragment correspond à plusieurs disques, le script refuse de
continuer et liste les candidats.

---

## Les commandes

### `list`

Affiche tous les disques avec taille, modèle, numéro de série, bus et chemin
stable. Lecture seule, aucun risque.

### `probe <disque>` — **destructif**

Mesure la capacité réelle en deux temps :

1. **Balayage grossier** — teste 1, 2, 4, 8… 16384 Gio jusqu'au premier échec.
2. **Dichotomie** — resserre l'intervalle jusqu'à une précision de 256 Mio,
   généralement en 7 itérations.

Chaque position testée fait l'objet d'une **double vérification**, et c'est le
point important :

- on écrit un marqueur unique au bloc 0 ;
- on écrit un second marqueur à la position testée ;
- on relit la position testée → détecte les zones mortes ;
- **on relit aussi le bloc 0** → détecte le rebouclage.

Cette seconde lecture est indispensable. Sur un disque à rebouclage, écrire à la
position P écrase physiquement le bloc 0, mais la relecture de P renvoie quand
même le bon marqueur. Tester P seul donnerait donc un faux « OK ». C'est
précisément le cas que `f3probe` gère bien et qu'un test naïf rate.

Le résultat est mémorisé dans `/var/lib/fakedrive/` pour la commande suivante.

### `format <disque>` — **destructif**

Crée un système de fichiers plafonné à la taille mesurée, **moins 3 % de marge**.

Le formatage se fait **directement sur le périphérique brut, sans table de
partitions**. Ce n'est pas un raccourci : c'est nécessaire. Une table GPT écrit
une copie de secours à la toute fin du disque — donc à 15,3 Tio, dans le vide —
et échoue avec `Input/output error`. Le MBR passe parfois, mais `parted` et
`fdisk` relisent la géométrie complète et refusent souvent l'opération.

Options :

```bash
sudo fakedrive format <disque> -t ext4 -L MACLE      # défaut
sudo fakedrive format <disque> -t vfat -L MACLE      # lisible sous Windows
sudo fakedrive format <disque> -s 48G                # forcer sans mesure préalable
```

`exfat` et `ntfs` ne sont pas proposés : leurs outils exigent une partition, ce
que ces périphériques n'acceptent pas.

### `verify <point de montage>`

Lance `f3write` puis `f3read` : remplit tout le volume et relit tout.
C'est la seule preuve réellement définitive.

À 12 Mo/s sur 56 Gio, comptez environ **1 h 20**. Lancez-le le soir.

Le rapport doit indiquer **0 octet perdu**. Sinon, refaites un `format` avec une
taille inférieure.

### `auto <disque>`

Enchaîne `probe` puis propose `format`. Le raccourci pour l'usage courant.

---

## Sécurités intégrées

- Refus catégorique si le disque porte le système de fichiers racine.
- Avertissement si le disque n'est ni amovible ni sur le bus USB.
- Refus si vous passez une partition (`/dev/sdb1`) au lieu du disque entier.
- Démontage automatique avant toute écriture.
- Confirmation par saisie du mot `DESTROY` — pas un simple `y/N`.
- Refus si un fragment de recherche correspond à plusieurs disques.

L'option `--yes` court-circuite la confirmation. Réservez-la aux scripts, et
seulement une fois sûr de la cible.

---

## Interpréter les résultats

**Disque authentique** — le dernier bloc répond, aucun rebouclage :

```
  ok  No fake capacity detected. The drive appears genuine.
    usable: 465.76 GiB
```

**Disque contrefait** :

```
  RESULT
    announced : 15.26 TiB
    real      : ~57.75 GiB

  xx  COUNTERFEIT DRIVE - overstated by a factor of ~270
```

Un facteur supérieur à 2 justifie un retour chez le vendeur. Les traces
`dmesg` (`Logical block address out of range`) et la sortie de `probe`
constituent un dossier difficile à contester.

---

## Limites connues

- Ne détecte pas une **mémoire vieillissante** : un disque authentique dont les
  cellules se dégradent passera le `probe` mais échouera au `verify`. D'où
  l'importance de la troisième étape.
- Le `probe` échantillonne, il ne teste pas chaque bloc. Seul `verify` est
  exhaustif.
- Les contrôleurs USB-SATA ne remontent pas toujours l'attribut « amovible ».
  Le script avertit au lieu de refuser — c'est à vous de vérifier la cible.
- Un disque déjà défaillant peut se déconnecter en cours de test. Si `dmesg`
  montre des resets USB en boucle, changez de câble ou de port avant de conclure.

---

## Avertissement

Ce script **écrit sur le périphérique ciblé**. Une erreur de cible détruit les
données. Vérifiez toujours le modèle, le numéro de série et la taille affichés
dans l'écran de confirmation avant de valider.

Fourni sans aucune garantie.
