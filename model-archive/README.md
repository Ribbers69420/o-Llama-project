# Modelarkiv: Qwen3.8-27B, originale vægte

Ét script, der henter `Qwen/Qwen3.8-27B` ved en fastlåst revision, kontrollerer hver fil to gange
uafhængigt af hinanden og skriver en oprindelsesfil, så arkivet kan efterprøves senere, også uden net.

| | |
|---|---|
| Model | [`Qwen/Qwen3.8-27B`](https://huggingface.co/Qwen/Qwen3.8-27B) |
| Revision | `37561816e66b5b9153b1b64c10968c18c1e6f4a0` (7. nov. 2026, nyeste på `main` pr. 28. nov. 2026) |
| Filer | 32, heraf 18 `.safetensors`-dele |
| Størrelse | 55.586.107.015 bytes = 55,59 GB = 51,77 GiB. Stifinder i Windows viser GiB, men kalder det "GB", så forvent at se ca. 51,7 dér. |
| Licens | Apache 2.0 (filen `LICENSE` følger med) |
| Login | Ikke nødvendigt. Repoet er ikke gated. |

## Filerne her

| Fil | Hvad den er |
|---|---|
| `Get-ModelArchive.ps1` | Scriptet |
| `manifests/Qwen3.8-27B@37561816.json` | Forventet størrelse og SHA-256 for alle 32 filer ved denne revision |

## Krav

- Windows 10 eller 11 med den indbyggede Windows PowerShell 5.1, eller PowerShell 7.
- Python 3.10 eller nyere ([python.org](https://www.python.org/downloads/windows/)). Scriptet bruger `py -3`, `python3` eller `python`, i den rækkefølge.
- Ca. 57,7 GB ledig plads på arkivdrevet: 55,59 GB til modellen og 2 GiB margen. Scriptet tjekker det, før det henter noget.
- Net til download. Senere verifikation kan køre helt uden net.

Scriptet installerer selv sit værktøj (`huggingface_hub 2.5.0` og `hf-xet 1.8.0`, ca. 41 MB) i et eget
virtuelt Python-miljø under arkivmappen. Det rører ikke din globale Python og kræver ikke, at `hf` ligger i PATH.

## Sådan kører du det

Hent repoet til workstationen, fx med `git clone`, og åbn PowerShell i mappen `model-archive`.

**1. Prøvekørsel.** Installerer værktøjet, tjekker plads og viser fillisten. Henter ingen modelfiler.

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Get-ModelArchive.ps1 -Root D:\AI-Models -DryRun
```

**2. Download og verifikation.**

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Get-ModelArchive.ps1 -Root D:\AI-Models
```

Skift `D:\AI-Models` til den mappe, du vil bruge. Bruger du PowerShell 7, så skriv `pwsh` i stedet for `powershell`.
`-ExecutionPolicy Bypass` gælder kun for netop den kørsel og ændrer ikke dine indstillinger.

Til sidst skal du se `Verifikation A ... passed`, `Verifikation B ... passed (32/32 files OK)` og exit-kode 0.

**3. Senere kontrol af arkivet, uden net:**

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Get-ModelArchive.ps1 -Root D:\AI-Models -VerifyOnly -Offline
```

Hver kørsel tilføjer en linje til `verification-history.txt`, så du kan se, hvornår arkivet sidst blev fundet intakt.

### Downloadtid

Ved fuld linjehastighed (beregnet ud fra bytetallet; din faktiske hastighed er lavere):

| Linje | Tid |
|---|---|
| 100 Mbit/s | ca. 74 min |
| 300 Mbit/s | ca. 25 min |
| 500 Mbit/s | ca. 15 min |
| 1 Gbit/s | ca. 7 min |

Bagefter hasher de to verifikationer hver især alle 55,6 GB. Hvor lang tid det tager, afhænger af disken; det har jeg ikke målt på Windows.

## Hvad du ender med

```
D:\AI-Models\
├── 01-Original-Weights\
│   └── Qwen3.8-27B\                 de 32 filer, uændrede
│       └── .cache\huggingface\      hf's egne metadata til genoptagelse; lad den ligge
├── 04-Runtimes\
│   ├── hf-cli\                      Python-miljøet med det fastlåste værktøj
│   └── hf-xet-cache\                Xet-cache, lagt her i stedet for på C:
└── 05-Provenance-And-Integrity\
    └── Qwen3.8-27B\
        ├── PROVENANCE.txt           repo, revision, dato, værktøjsversioner, resultater
        ├── SHA256SUMS               SHA-256 for hver fil, standardformat
        ├── Qwen3.8-27B@37561816.json  kopi af manifestet
        ├── verification-history.txt én linje pr. kørsel
        └── runs\<tidsstempel>\      logs fra hver kørsel
```

`PROVENANCE.txt` og `SHA256SUMS` skrives første gang, alt er verificeret, og overskrives aldrig. `SHA256SUMS` kan
også kontrolleres på Linux med `sha256sum -c` fra modelmappen.

## De to verifikationer

| | A: Hugging Face | B: Manifest |
|---|---|---|
| Kommando | `hf cache verify --fail-on-missing-files --fail-on-extra-files` | SHA-256 med PowerShell's `Get-FileHash` |
| Sammenligner med | Checksums, som Hugging Face oplyser nu | `manifests/Qwen3.8-27B@37561816.json`, som ligger i git |
| Kræver net | Ja | Nej |
| Kræver Python | Ja | Nej |

Begge fejler, hvis en fil mangler, har forkert indhold, eller hvis der ligger en ukendt fil i modelmappen.
Scriptet afgør resultatet på exit-koden, ikke på teksten i output.

Manifestet er bygget sådan: for de 18 vægtfiler og `tokenizer.json` er SHA-256 lig med det LFS-id, Hugging Face
oplyser for revisionen. For de øvrige 13 filer er SHA-256 beregnet fra en download, hvis git-blob-SHA-1 matchede
Hugging Faces egen værdi.

## Når noget går galt

| Det ser du | Gør dette |
|---|---|
| Download stopper (net, dvale, Ctrl+C) | Kør samme kommando igen. Færdige filer hentes ikke igen. Den fil, der var i gang, hentes forfra. |
| `HASH-MISMATCH` eller `SIZE-MISMATCH` | Kør igen med `-Repair`. Den sletter kun de filer, der ikke matcher, henter dem og verificerer igen. |
| `MISSING` | Kør uden `-VerifyOnly`, så de manglende filer hentes. |
| `EXTRA` | En fil i modelmappen, der ikke hører til modellen. Scriptet sletter den aldrig. Flyt den selv. |
| `Fandt ikke Python 3.10` | Installér Python og kør igen. |
| `For lidt plads` | Frigør plads eller vælg et andet drev med `-Root`. |

`-MaxWorkers` styrer, hvor mange filer der hentes samtidig. Standard er 1, så en afbrydelse højst koster én fil
(op til 3,99 GB). Med `-MaxWorkers 8` kan det gå hurtigere på en hurtig linje, men en afbrydelse kan så koste op
til otte halvt hentede filer. Sæt gerne Windows til ikke at gå i dvale under downloaden.

Exit-koder: 0 = alt verificeret, 1 = forudsætning mangler, 2 = download fejlede, 3 = verifikation fejlede.

## Hvad er kontrolleret, og hvad er ikke

**Kildekontrolleret mod Hugging Face's API (28. nov. 2026):** repo, revision, fillisten på 32 filer, hver fils
størrelse og hash, licensen (Apache 2.0) og at repoet ikke er gated.

**Kørt og observeret i en Linux-container med PowerShell 7.5.4, Python 3.13, huggingface_hub 2.5.0 og hf-xet 1.8.0:**

- `hf download --dry-run` ved den fastlåste revision lister 32 filer, i alt 55,6 GB.
- De 14 filer, der ikke er vægtfiler, blev hentet og matchede manifestet. Én vægtfil (`model-00005-of-00018`, 2,1 GB)
  blev hentet, og dens SHA-256 matchede manifestet.
- Hele scriptet er kørt ende til ende mod et lille testrepo (`hf-internal-testing/tiny-random-gpt2`, 10 filer), med
  disse udfald: frisk download, genkørsel, 1 bit ændret, afkortet fil, ekstra fil, offline uden Python i PATH,
  ugyldig revision (exit 2 efter genforsøg) og `-Repair`.
- Med det rigtige Qwen-manifest: `-DryRun`, og `-VerifyOnly` på en delvis download (14 OK, 18 MISSING, exit 3).
- En afbrudt download efterlod ingen delvis fil. Den fil, der var i gang, skal hentes forfra.
- Ændres en fils indhold, mens dens tidsstempel bevares (bit rot), opdager en ny `hf download` det ikke. Begge
  verifikationer gør, og `-Repair` retter det.
- PSScriptAnalyzer 1.24.0 fandt 0 kompatibilitetsproblemer mod Windows PowerShell 5.1-profilen. En kontrolprøve
  med PowerShell 7-kode blev fanget af de samme regler, så nul-resultatet er reelt.

**Ikke kørt:**

- Scriptet er ikke kørt på Windows eller i Windows PowerShell 5.1. Kompatibiliteten bygger på den statiske analyse ovenfor.
- Den fulde download på 55,6 GB er ikke kørt. 17 af de 18 vægtfiler er ikke hentet her; deres hash i manifestet er
  den værdi, Hugging Face oplyser, ikke en hash jeg selv har beregnet af filen.
- Ingen inference. Scriptet henter og verificerer modellen; det kører den ikke.

## Andre modeller

Scriptet læser alt modelspecifikt fra manifestet (`-Manifest <sti>`), så FP8-udgaven eller en anden model kræver
kun et nyt manifest bygget på samme måde. Der følger ikke noget værktøj med til at bygge manifester.
Bemærk, at `Qwen3.8-Flash-Next` er gated på Hugging Face og kræver login og accept af vilkår.
