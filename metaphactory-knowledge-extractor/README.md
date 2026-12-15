# Knowledge Extractor module

[Knowledge Extractor](#) is a document-annotation service. This module wires it into a service-template-derived instance so it can be deployed alongside metaphactory. Documents uploaded through metaphactory land in a shared docker volume that Knowledge Extractor reads from; vocabularies are handed off to Knowledge Extractor for cartridge conversion via a second shared volume; Knowledge Extractor is reached over the internal docker network only — no host ports are exposed.

## Services

| Service | Image | Purpose |
|---|---|---|
| `knowledge-extractor` | `$KNOWLEDGE_EXTRACTOR_IMAGE` | Document-annotation service |
| `knowledge-extractor-init` | `$METAPHACTORY_IMAGE` | One-shot helper that prepares the shared-volume layout on first `up` (reuses the metaphactory image to keep the external-image footprint small) |
| `knowledge-extractor-cartridges-migrate` | `$KNOWLEDGE_EXTRACTOR_IMAGE` | One-shot helper that keeps `cartridge_install_storage` in step with the image before Knowledge Extractor starts; see [Upgrading the Knowledge Extractor image](#upgrading-the-knowledge-extractor-image) |
| `knowledge-extractor-cartridges-reinstall` | `$METAPHACTORY_IMAGE` | One-shot helper that installs the cartridges a migration queued again, once Knowledge Extractor is healthy |

## Ports

All Knowledge Extractor ports are internal-only — reachable from inside the docker compose project as `http://knowledge-extractor:<port>`, not exposed on the host.

| Port | Purpose | Used by |
|---|---|---|
| 9081 | OCP Management (Proc Manager API) | bundled `/bundled/apps/knowledge-extractor` via `ocpProcApiUrl` |
| 9083 | OCM Management | bundled `/bundled/apps/knowledge-extractor` via `ocpMgmtApiUrl` |

## Deploying with Knowledge Extractor

### 1. Create the instance

Follow the standard "Initial Deployment" flow in the [top-level README](../README.md): copy `service-template` to a new folder, copy one of the `database-config` `.env` variants to `.env`, and set a unique `COMPOSE_PROJECT_NAME`. For example, for the GraphDB-bundled variant:

```sh
cp -r service-template my-deployment
cd my-deployment
cp ./database-config/.env_graphdb .env
```

(Use `.env_default`, `.env_rdfox`, or `.env_stardog` instead for another backend.)

### 2. Append the Knowledge Extractor module to `COMPOSE_FILE` in the instance `.env`

Insert `../metaphactory-knowledge-extractor/docker-compose.yml` before `./docker-compose.overwrite.yml`, for example:

```sh
COMPOSE_FILE=./docker-compose.base.yml:../metaphactory/docker-compose.yml:../metaphactory-graphdb/docker-compose.yml:./database-config/docker-compose.graphdb.yml:../metaphactory-knowledge-extractor/docker-compose.yml:./docker-compose.overwrite.yml
```

### 3. Place the Knowledge Extractor license

Knowledge Extractor requires a license file. Place it as `knowledge-extractor.license` in the root of the instance folder you created in step 1 (the `service-template` copy, e.g. `my-deployment/`), alongside your `.env`:

```sh
# in the instance folder
cp /path/to/your-knowledge-extractor.license ./knowledge-extractor.license
```

The module bind-mounts this file (resolved relative to the instance folder) into the Knowledge Extractor container as `/opt/ocm/ocmsvc/data/licenses/ocm.lic`.

### 4. Adjust the Content Security Policy and X-Frame-Options (required)

Knowledge Extractor's digital-document page renders uploaded PDFs inline by
embedding them in an `<object>` element. The default policy sent by the nginx
proxy (`object-src 'none'` and `X-Frame-Options: DENY`) does not permit this, so
it must be widened in the deployment. Add the following to the `metaphactory`
service in your instance's `docker-compose.overwrite.yml`:

```yaml
services:
  metaphactory:
    environment:
      - "CONTENT_SECURITY_POLICY=default-src 'self'; script-src 'self' 'unsafe-eval'; style-src 'self' 'unsafe-inline'; object-src 'self'; img-src 'self' https: data: blob:; font-src 'self' data:;"
      - "X_FRAME_OPTIONS=SAMEORIGIN"
```

Without this override, PDF documents will not display on the Knowledge Extractor document page.

### 5. Start

```sh
# in the instance folder
docker compose up -d
```

## How it integrates

- **Networking.** Both metaphactory and Knowledge Extractor attach to `knowledge_extractor_network`. metaphactory addresses Knowledge Extractor as `http://knowledge-extractor:<port>` — the bundled app at `/bundled/apps/knowledge-extractor` (activated via `MP_APP_KNOWLEDGE_EXTRACTOR`) uses these service-name DNS entries directly.
- **External access.** None. Knowledge Extractor exposes no host ports.
- **Shared volumes.** Six named volumes are declared by this module:
  - `document_storage` — mounted at `/opt/ocm/ocmsvc/data/documents` in Knowledge Extractor and `/storage/documents` in metaphactory. The `knowledge-extractor-init` helper creates a `file/` subdirectory plus an `assets -> file` symlink before either service starts.
  - `vocabulary_storage` — the vocabulary hand-off: metaphactory writes the SKOS TTL a vocabulary is converted from to `/storage/vocabularies`; Knowledge Extractor reads it read-only at `/opt/ocm/ocmsvc/data/vocabularies` when running `convertWithVocabulary`.
  - `cartridge_storage` — Knowledge Extractor's own persistent store for converted cartridges, mounted at `/opt/ocm/ocmsvc/data/cartridges`. metaphactory does not mount or write to this volume.
  - `cartridge_install_storage` — Knowledge Extractor's installed cartridges, mounted at `/opt/ocm/ocmsvc/progs/cartridges`: `_generated/` (compiled dictionaries, configurations, version history and `lastOcidRange.txt`, the counter for newly assigned concept IDs) and every cartridge installed at runtime, such as `knowledge/` from a relation job. It is seeded from the image on first start and migrated when `KNOWLEDGE_EXTRACTOR_IMAGE` changes, see [Upgrading the Knowledge Extractor image](#upgrading-the-knowledge-extractor-image). metaphactory does not mount this volume.
  - `temp_document_storage` — metaphactory-only scratch volume at `/storage/temp-documents`.
  - `knowledge_extractor_logs` — persists Knowledge Extractor's logs, mounted at `/opt/ocm/ocmsvc/data/logs`. metaphactory does not mount this volume.

## Configurable env vars

The module provides a sensible default for the following — set it in the instance `.env` only if you want to override:

| Var | Default | Purpose |
|---|---|---|
| `KNOWLEDGE_EXTRACTOR_IMAGE` | `metaphacts/knowledge-extractor:6.1.0-2026-09-28` | Docker image used for the `knowledge-extractor` service; override to run a different Knowledge Extractor image |

## LLM relation extraction

The module is prepared for Knowledge Extraction Jobs (LLM relation extraction). For the remaining configuration in your instance, such as the language model, see the [Knowledge Extraction help page](https://help.metaphacts.com/resource/Help:KnowledgeExtraction).

## Upgrading the Knowledge Extractor image

Change `KNOWLEDGE_EXTRACTOR_IMAGE` in `.env` and run `docker compose up -d`. Knowledge Extractor images differ in their pre-installed cartridges (e.g. the `empty` and `biomedical` variants), and `cartridge_install_storage` would hide a new image's cartridges, so two one-shot services take care of the volume on every `up`:

1. `knowledge-extractor-cartridges-migrate` runs before Knowledge Extractor starts:
   - If the volume already holds the image's setup version (`_generated/_version-<id>.json`), the base cartridges are the same and nothing changes. This is the case for every restart and for a new tag of the same variant.
   - Otherwise it rebuilds the volume from the new image. It keeps the higher of the two concept ID counters (`lastOcidRange.txt`), and queues every dictionary cartridge installed at runtime for reinstall. Cartridges only the previous image shipped are dropped; the new image's are activated. Cartridges in `knowledge/` are not reinstalled: metaphactory installs them per extraction job.
2. `knowledge-extractor-cartridges-reinstall` runs once Knowledge Extractor is healthy and installs the queued cartridges again from their ZIPs in `cartridge_storage`, in one batch. Annotation pauses during the following setup, which recompiles every installed cartridge.

`docker compose up -d` returns before the reinstall has finished. Follow it with:

```sh
docker compose logs -f knowledge-extractor-cartridges-migrate knowledge-extractor-cartridges-reinstall
```

### When the migration stops

- **`no ZIP in cartridge_storage ... for runtime-installed cartridge(s)`**: a cartridge installed at runtime cannot be installed again, so the migration changes nothing and Knowledge Extractor does not start. Put the ZIP back into `cartridge_storage` under `converted/`, or switch back to the previous image, and run `docker compose up -d` again.
- **An interrupted migration** (e.g. the host stopped) resumes on the next `up`: the decisions are kept in `.migrate-state` in the volume until the migration is done.
- **A failed reinstall** keeps its queue (`.reinstall-pending` in the volume) and is retried on the next `up`. Until then, annotation jobs that use those cartridges fail with `OCID ancestor manager currently not available`.

Never edit `lastOcidRange.txt` by hand, and never lower it: a lower counter assigns concept IDs again that existing annotations already use.

## Redeploying from scratch

```sh
docker compose down
docker volume rm <project>_document_storage <project>_vocabulary_storage <project>_cartridge_storage <project>_cartridge_install_storage <project>_temp_document_storage <project>_knowledge_extractor_logs
docker compose up -d
```

The `knowledge-extractor-init` service repopulates the `file/` + `assets` layout on next `up`.
