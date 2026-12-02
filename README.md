# TaxonomyOntologyConverter

TaxonomyOntologyConverter is a Julia research-software package for transforming
taxonomy documents into OWL ontologies. An LLM can extract concepts and
relationships into a typed intermediate template; Julia validates that template,
builds an LLM-independent ontology model, and serializes the model as RDF/XML
that can be inspected in Protégé.

The package does not include an LLM provider or automatically apply enrichment
suggestions. The bundled runnable example uses a deterministic mock provider so
the basic workflow can be reproduced without credentials or network access.

## Architecture

```text
Taxonomy file
    → load, parse, validate
    → provider-neutral LLM extraction
    → intermediate JSON template
    → template validation
    → deterministic ontology model
    → ontology validation
    → RDF/XML (.owl)
    → Protégé
```

The implementation is divided into nested Julia modules:

- `Taxonomy` loads input files, detects their format, normalizes text, and
  performs input validation.
- `Template` defines the intermediate representation, validation rules, and
  JSON serialization.
- `LLM` defines the provider interface, extraction prompt, mock provider, and
  structured response parsing.
- `Ontology` defines the semantic model, deterministic template conversion,
  model validation, and RDF/XML serialization.
- `Enrichment` offers manual ontology edits and reviewable LLM proposals.
- `Utils` is reserved for shared utilities; logging and configuration helpers
  are not implemented yet.

## Installation

Use Julia 1.11 or newer. From a checkout of this repository, instantiate the
project environment:

```sh
julia --project=. -e 'using Pkg; Pkg.instantiate()'
```

Then load the package from the repository root:

```sh
julia --project=.
```

```julia
using TaxonomyOntologyConverter
```

RDF.jl is currently unregistered and is pinned to a reviewed git revision in
`Project.toml`. The package does not install or configure an LLM provider.

## Desktop interface

A small window lets you drag a file in and save the resulting ontology. Start it
from the repository root:

```sh
julia --project=. bin/interface.jl
```

The converter opens in its own window (a Chrome, Edge, Chromium or Brave app
window, or a browser tab if none is installed). Drop a PDF, text, Markdown,
JSON, CSV, HTML, or XML file, optionally enter a page range for a PDF (`1-14`),
and press **Convert**. The result line links to the `.owl` file, the extracted
text, and the intermediate template. Closing the window quits.

The extraction model is chosen automatically: a local Ollama model when Ollama
is running, otherwise Claude when `ANTHROPIC_API_KEY` is set. Click **[change]**
next to the model name to pick another one. Command-line options:

| Option | Effect |
| --- | --- |
| `--provider ollama --model llama3.2` | local model through Ollama |
| `--provider openai --base-url URL --model NAME` | any OpenAI-compatible server (`OPENAI_API_KEY` is sent if set) |
| `--provider claude [--model ID]` | Claude API with `ANTHROPIC_API_KEY` |
| `--provider demo` | canned answer for the Bandara et al. (2020) paper only |
| `--browser`, `--no-open`, `--port 9000` | open a browser tab, open nothing, or change the port |

The interface runs on this computer only (127.0.0.1) and rejects requests from
web sites. Uploads and results are kept in a temporary folder deleted when the
program exits. API keys typed into the window are kept in memory only.
Conversions in the interface run `Template.repair`, which fixes common
structural mistakes in a model's answer; the corrections are listed under the
result. From Julia, the same interface is `serve_interface(; llm, port, open)`.

## Extraction models

Any provider implements `LLM.AbstractLLM`; pass it as `llm` to
`convert_taxonomy`.

- **Local models with [Ollama](https://ollama.com)** (free; nothing leaves your
  computer): install Ollama, run `ollama pull llama3.2` (or a larger model), then
  `LLM.OllamaLLM(model="llama3.2")`. The context window is sized to the document
  automatically, and models too small for the document are rejected with a
  clear message instead of silently cutting it off. Small models (3B parameters)
  run quickly but find only the top-level concepts; 14B or larger models give
  much better hierarchies and relationships.
- **OpenAI-compatible servers**: `LLM.OpenAICompatibleLLM(base_url=..., model=...,
  api_key="")` works with local servers such as LM Studio
  (`http://localhost:1234/v1`) or llama.cpp's `llama-server`
  (`http://localhost:8080/v1`), and with hosted services that offer the same API.
- **Claude**: `LLM.ClaudeLLM()` calls the Claude Messages API with the key in
  `ANTHROPIC_API_KEY`. It defaults to the `claude-opus-5-5` model at `high`
  effort, streams the response, and enables server-side refusal fallback. Pass
  `model`, `effort`, or `max_tokens` to change these.

```julia
const LLM = TaxonomyOntologyConverter.LLM
result = convert_taxonomy("paper.pdf"; llm=LLM.OllamaLLM(model="llama3.2"),
                          output_path="paper.owl", pages=1:14, repair=true)
result.repairs  # corrections made to the model's answer
```

### Papers that present a taxonomy

A research paper usually *presents* a taxonomy (for example "a taxonomy of
consumer privacy concerns", shown in a figure) among much other material. Pass
`locate=true` to extract that taxonomy rather than a classification of the whole
paper: the model is first asked which taxonomy the document presents, its
subject, where it is described, and its top-level categories
(`LLM.locate_taxonomy`), and extraction is then limited to it. `focus` names
the taxonomy wanted when a document contains several:

```julia
result = convert_taxonomy("paper.pdf"; llm=llm, output_path="paper.owl",
                          locate=true, focus="privacy concerns in e-commerce")
result.target  # the taxonomy that was identified
```

For small local models, `extraction=:staged` goes further and splits the work
into short questions, each building on the identified taxonomy:

1. which taxonomy the document presents (as above);
2. its hierarchy: every category with its parent, including grouping levels
   (such as general versus specific) and categories proposed for future
   research, each with a supporting quote;
3. whether the document groups its categories into higher-level groups (such as
   general versus specific concerns), asked on its own; each category left
   outside the groups is then placed with its own short question, and moved only
   when the model quotes a sentence that really appears in the document;
4. for each category, its definition and the sub-categories the document names;
5. the relationships the document states between the categories.

The template is then assembled in Julia, so the model never writes identifiers
or the full template format. Every prompt begins with the same document text,
so Ollama reads the document once and reuses that work for the later steps.

```julia
result = convert_taxonomy("paper.pdf"; llm=LLM.OllamaLLM(model="gemma3:27b"),
                          output_path="paper.owl", extraction=:staged, repair=true,
                          progress=println)
```

The interface uses staged extraction for PDF, text, Markdown and HTML files with
local and OpenAI-compatible models, and one extraction request after locating
the taxonomy with Claude (where repeating the document costs more). It shows the
current step while converting and the identified taxonomy under the result; its
"Taxonomy to extract" field sets `focus`.

When the model's template has no `iri` in its metadata, the pipeline derives
one from the input file name (`https://example.org/taxonomy-ontology-converter/<name>`).

## Taxonomy input format

`convert_taxonomy(path; ...)` accepts a path to a non-empty text file or a PDF.
The loader recognizes `.json`, `.csv`, `.html`/`.htm`, `.md`/`.markdown`,
`.xml`, `.txt`, and `.pdf` extensions. Unknown extensions are treated as text.

At present, parsing normalizes line endings and checks JSON syntax for `.json`
files. It does not interpret CSV columns, XML elements, HTML, or Markdown into a
taxonomy structure. Those documents are passed as text to the configured LLM
for extraction. The LLM provider is responsible for handling input size limits
and any provider-specific document processing.

### PDF input

PDF files, such as research papers that describe a taxonomy, are converted to
readable UTF-8 text with Poppler's `pdftotext` (installed automatically through
the `Poppler_jll` package). Extraction follows the reading order of
multi-column layouts, and removes page numbers and running headers/footers that
repeat across pages. The LLM is told the input is text extracted from a PDF and
that the taxonomy may be described in prose.

Use `pages` to limit extraction to a page range, for example to skip a paper's
reference list:

```julia
result = convert_taxonomy("paper.pdf"; llm=my_llm, output_path="paper.owl", pages=1:14)
```

Limitations: text inside figures stored as images (for example a taxonomy
diagram) is not recovered, tables lose their layout, and scanned PDFs without
a text layer raise `Taxonomy.PDFExtractionError` because they need OCR first.
To inspect the text the LLM will receive, run:

```sh
julia --project=. examples/pdf_to_text.jl paper.pdf 1 14
```

This writes `data/intermediate/paper.txt`. `Taxonomy.extract_pdf_text(path;
pages)` returns the same text from Julia.

The bundled text example is an indented hierarchy:

```text
Artificial intelligence
  Machine learning
    Deep learning
```

See [`data/input/example-taxonomy.txt`](./data/input/example-taxonomy.txt).

## Intermediate template

The intermediate representation keeps extraction independent of both a
particular LLM and OWL serialization. It contains:

- Concepts/classes with IDs, optional names and descriptions, labels, optional
  parent IDs, and metadata.
- Object relationships with IDs, names, source and target concept IDs,
  descriptions, and metadata.
- Data properties with IDs, names, value types, optional concept domains,
  descriptions, and metadata.
- Template schema version and metadata, including an optional ontology IRI.

Incomplete fields can be represented during extraction; `Template.validate`
reports missing required fields, duplicate IDs, invalid references, and
hierarchy cycles. `Template.from_json`/`to_json` and `from_dict`/`to_dict`
support JSON interchange. The bundled example is
[`data/intermediate/example-template.json`](./data/intermediate/example-template.json).

```julia
using TaxonomyOntologyConverter
const Template = TaxonomyOntologyConverter.Template

template = Template.from_json(read("data/intermediate/example-template.json", String))
issues = Template.validate(template)
isempty(issues) || error(issues)
```

## LLM extraction

The LLM is asked for the intermediate JSON template, not OWL. Julia parses and
validates the response before the pipeline continues. The provider-neutral
interface is `TaxonomyOntologyConverter.LLM.AbstractLLM`; a provider implements
`TaxonomyOntologyConverter.LLM.complete(llm, prompt)` and returns response
text. No API key is embedded in the package. Provider credentials should be
read from environment variables or the provider's recommended configuration
mechanism.

`LLM.MockLLM` is included for tests and offline examples. It returns a supplied
response verbatim; it does not perform extraction itself.

## Ontology generation

`Ontology.generate_ontology(template)` maps a validated template to the
in-memory ontology model without an LLM call. Concepts become classes and
parent IDs become subclass axioms. Object relationships become object
properties with source and target domains/ranges; data properties map to
datatype properties. Labels, definitions, and metadata are retained as
annotations where applicable. Generation processes entities deterministically
and validates the resulting model.

The ontology model can also represent individuals, relationship assertions,
annotations, and class restrictions for later enrichment.

## OWL output

`Ontology.save_ontology(ontology, path)` validates the model and writes RDF/XML
to the requested path. RDF.jl constructs the RDF graph, and EzXML writes the
RDF/XML document. The output includes available ontology metadata, classes,
subclass axioms, properties, individuals, annotations, and restrictions.

When entities use local identifiers (for example `deep-learning`), provide an
absolute ontology IRI in template metadata, such as
`"iri": "https://example.org/my-ontology"`. Local IDs are resolved against
that base; absolute entity IRIs can be used without a base IRI.

## Protégé usage

1. Run the example or your own conversion and note the generated `.owl` path.
2. Open Protégé.
3. Use **File → Open** and select the `.owl` file.
4. Inspect the ontology hierarchy, entities, annotations, and axioms.

RDF/XML is used so the generated file can be opened directly in Protégé.

## Ontology enrichment

Manual enrichment and LLM-assisted enrichment operate on the same
`OntologyModel`. LLM enrichment only returns structured suggestions; it never
mutates the ontology. Review proposals, explicitly accept selected suggestion
IDs, validate the result, and then export the updated ontology.

```julia
const Enrichment = TaxonomyOntologyConverter.Enrichment
const Ontology = TaxonomyOntologyConverter.Ontology
const Template = TaxonomyOntologyConverter.Template

template = Template.from_json(read("data/intermediate/example-template.json", String))
ontology = Ontology.generate_ontology(template)
Enrichment.add_class!(
    ontology,
    "Mammal";
    parent="species",
    definition="A warm-blooded vertebrate.",
)
Enrichment.add_object_property!(
    ontology,
    "lives-in";
    domains=["Mammal"],
    ranges=["habitat"],
)
Enrichment.add_restriction!(
    ontology,
    "Mammal",
    "lives-in";
    kind=:some_values_from,
    value="habitat",
)
Ontology.save_ontology(ontology, "data/output/enriched.owl")
```

For LLM proposals, call `Enrichment.propose_enrichment(llm, ontology, dataset)`,
inspect `proposal.suggestions`, then call
`Enrichment.apply_suggestions!(ontology, proposal, accepted_ids)` with only the
IDs approved by the user. Rejected or unreviewed suggestions are not applied.

## Examples

From the repository root, run the complete local workflow:

```sh
julia --project=. examples/basic_conversion.jl
```

The example pairs the bundled taxonomy with a matching canned JSON extraction
in [`examples/mock-extraction.json`](./examples/mock-extraction.json). It
writes `data/output/example-pipeline.owl`; open that file in Protégé. Replace
`MockLLM` with an implementation of `LLM.AbstractLLM` to connect a real
provider.

To convert a PDF paper end to end:

```sh
julia --project=. examples/pdf_conversion.jl path/to/s12525-019-00375-6.pdf 1 14
```

This extracts text from Bandara, Fernando & Akter (2020), *Privacy concerns in
E-commerce: A taxonomy and a future research agenda*, and writes
`data/output/s12525-019-00375-6.owl`. The PDF is not bundled. The example's
`MockLLM` returns a hand-written extraction of that paper's taxonomy
([`examples/privacy-paper-extraction.json`](./examples/privacy-paper-extraction.json)),
so other PDFs need a real LLM provider.

## Testing

Run the package test suite from the repository root:

```sh
julia --project=. -e 'using Pkg; Pkg.test()'
```

Or, in the Julia REPL:

```julia
] test
```

Tests cover taxonomy loading/parsing/validation, PDF text extraction, template creation and
validation, mock LLM extraction, ontology generation and validation, RDF/XML
serialization, enrichment review/application, end-to-end conversion, template repair, the
Claude, Ollama and OpenAI-compatible providers (against local fake servers), and
the interface.
Tests do not require API credentials or network access.

## Project structure

```text
.
├── Project.toml
├── README.md
├── .gitignore
├── examples/
│   ├── basic_conversion.jl
│   ├── mock-extraction.json
│   ├── pdf_conversion.jl
│   ├── pdf_to_text.jl
│   └── privacy-paper-extraction.json
├── data/
│   ├── input/
│   ├── intermediate/
│   └── output/
├── bin/
│   └── interface.jl
├── src/
│   ├── TaxonomyOntologyConverter.jl
│   ├── pipeline.jl
│   ├── taxonomy/
│   ├── template/
│   ├── llm/
│   ├── ontology/
│   ├── enrichment/
│   ├── interface/
│   └── utils/
├── docs/
└── test/
    ├── runtests.jl
    ├── taxonomy/
    ├── template/
    ├── llm/
    ├── ontology/
    ├── enrichment/
    └── pipeline/
```
