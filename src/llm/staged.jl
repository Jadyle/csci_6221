export staged_extraction, prefers_staged

"""
    prefers_staged(llm) -> Bool

Whether staged extraction suits this provider: true for local and
OpenAI-compatible model servers, which are often small models and reuse the
cached document between steps; false otherwise (for example Claude, where one
request per document costs less).
"""
prefers_staged(::AbstractLLM) = false

# Staged extraction for small models: instead of one large request for the whole
# template, the model answers several short questions about the taxonomy that
# `locate_taxonomy` identified, and the template is assembled here in Julia.
# Every prompt begins with the same document block, so model servers that cache
# prompt prefixes (Ollama, llama.cpp) read the document only once.

const _STAGED_MAX_SUBCATEGORIES = 8

function _target_summary(target::TaxonomyTarget)
    lines = ["The taxonomy, identified in the document beforehand:"]
    target.title === nothing || push!(lines, "- Title: $(target.title)")
    target.subject === nothing || push!(lines, "- It classifies: $(target.subject)")
    target.location === nothing || push!(lines, "- Described in: $(target.location)")
    isempty(target.categories) || push!(lines, "- Categories named so far: $(join(target.categories, "; "))")
    target.notes === nothing || push!(lines, "- Notes: $(target.notes)")
    return join(lines, "\n") * "\n"
end

const _STRUCTURE_TASK = """
TASK: describe the hierarchy of this taxonomy. Do not write definitions yet.
List every category of the taxonomy with its parent:
- The root is the subject the taxonomy classifies.
- If the document groups categories into higher-level groups (look for headings or sentences
  such as "themes related to ...", "under ... we identified", "two types of ..."), include
  each group as a category under the root and put its members under it.
- Include categories the document proposes as new or potential (for example for future
  research), placed under the group the document says they belong to, and mark them as proposed.
- Use the document's wording for names. Do not add the document's sections, methods, or examples.
- For every category, quote a short phrase from the document that shows where it belongs.

Return exactly one JSON object and no commentary:
{"root": "name of the root",
 "categories": [{"name": "category name", "parent": "name of its parent: the root or another category",
                 "proposed": false, "evidence": "short quote from the document"}]}
"""

_grouping_task(names) = """
TASK: check one thing only: does the document group the following categories of this taxonomy
into a small number of higher-level groups?
$(join(("- " * n for n in names), "\n"))
Look for headings or sentences that sort the categories, such as "themes related to general ...",
"themes on specific ...", "two levels", or "two types of ...". Only use groups the document names.
Each category belongs to at most one group. Categories proposed for future research belong to the
group the document says they inform.

Return exactly one JSON object and no commentary:
{"groups": [{"name": "group name as in the document", "members": ["category name", ...],
             "evidence": "short quote from the document that names the group"}]}
Return {"groups": []} if the document does not group these categories.
"""

_placement_task(name, groups) = """
TASK: answer one question only. The taxonomy groups its categories into: $(join(groups, "; ")).
Which of these groups does the category "$name" belong to, according to the document?
First find the sentence in the document that relates "$name" (or the idea it names) to one of the
groups, for example that it informs, belongs to, or concerns that kind of concern, and copy it
word for word. Then name the group that this sentence mentions.

Return exactly one JSON object and no commentary, with the quote first:
{"evidence": "the sentence copied word for word from the document",
 "group": "the group the sentence mentions, one of the group names above, or null if none"}
"""

_category_task(name, parent, siblings) = """
TASK: describe one category of this taxonomy: "$name" (its parent is "$parent").
Other categories of the taxonomy: $(join(siblings, "; ")).
Give its definition as the document describes it, in one or two sentences, and the
sub-categories the document explicitly names as part of "$name" (for example in a figure, a
list, or a sentence like "... includes A, B and C"). Do not list other categories of the
taxonomy, examples, studies, or authors as sub-categories. Use [] when there are none.

Return exactly one JSON object and no commentary:
{"definition": "...", "subcategories": [{"name": "...", "definition": "..."}]}
"""

_relationship_task(names) = """
TASK: list relationships between categories of this taxonomy that the document states, other
than one category being part of another. Typical relationships say that one category affects,
reduces, increases, builds, or is traded off against another.
Use only these category names, written exactly as here:
$(join(("- " * n for n in names), "\n"))
Include a relationship only when the document states it; quote the phrase that states it.

Return exactly one JSON object and no commentary:
{"relationships": [{"source": "category name", "relationship": "short verb phrase",
                    "target": "category name", "evidence": "short quote from the document"}]}
Return {"relationships": []} when the document states none.
"""

# Ask for a JSON object; return the parsed Dict or `nothing` if the answer is unusable.
function _ask_json(llm::AbstractLLM, prompt::AbstractString)
    response = complete(llm, prompt)
    response isa AbstractString || return nothing
    first_brace, last_brace = findfirst('{', response), findlast('}', response)
    (first_brace === nothing || last_brace === nothing || last_brace < first_brace) && return nothing
    parsed = try
        JSON.parse(response[first_brace:last_brace])
    catch error
        error isa InterruptException && rethrow()
        return nothing
    end
    return parsed isa AbstractDict ? parsed : nothing
end

_name(value) = value isa AbstractString && !isempty(strip(value)) ? String(strip(value)) : nothing

# Models sometimes fill a field they cannot answer with a placeholder.
function _definition(value)
    text = _name(value)
    text === nothing && return nothing
    plain = lowercase(strip(text, ['[', ']', '(', ')', '.', ' ']))
    (isempty(plain) || plain in ("none", "null", "n/a", "na", "unknown", "no definition")) && return nothing
    occursin(r"^(it is |this is |the category is )?not (explicitly |clearly |directly )?(defined|described|stated|mentioned|provided|specified|given)\b",
             plain) && return nothing
    return text
end
_key(name) = lowercase(replace(strip(name), r"\s+" => " "))

# Normalize text for checking that a quote really appears in the document.
_normalized(text) = lowercase(replace(replace(text, r"[‘’“”\"']" => ""), r"[\s\-–—]+" => " "))

# The group a quote names: the group whose distinguishing words (those not shared
# with the other groups' names) appear in it, if exactly one does.
function _group_named_in(quote_text, group_names)
    words(name) = Set(split(_normalized(name)))
    text = " " * _normalized(quote_text) * " "
    named = String[]
    for name in group_names
        own = setdiff(words(name), union((words(other) for other in group_names if other != name)...))
        isempty(own) && continue
        any(word -> occursin(" $word ", text), own) && push!(named, name)
    end
    return length(named) == 1 ? only(named) : nothing
end

mutable struct _StagedConcept
    name::String
    parent::Union{Nothing,String}   # key of the parent concept
    description::Union{Nothing,String}
    metadata::Dict{String,Any}
end

"""
    staged_extraction(llm, taxonomy, target; progress=_ -> nothing) -> (template, notes)

Extract the taxonomy described by `target` in several short steps: its hierarchy,
whether its categories are grouped into higher-level groups, each category's
definition and sub-categories, then the relationships between categories. The template is assembled in Julia from the answers, so the
model never has to produce identifiers or the full template format. `progress`
is called with a short description of each step. `notes` lists answers that
could not be used.
"""
function staged_extraction(llm::AbstractLLM, taxonomy, target::TaxonomyTarget; progress=_ -> nothing)
    document = _document_block(taxonomy)
    document_text = _normalized(taxonomy_text(taxonomy))
    summary = _target_summary(target)
    notes = String[]
    concepts = Dict{String,_StagedConcept}()   # by key
    order = String[]

    function add!(name, parent_key; description=nothing, metadata=Dict{String,Any}())
        key = _key(name)
        haskey(concepts, key) && return key
        concepts[key] = _StagedConcept(name, parent_key, description, metadata)
        push!(order, key)
        return key
    end

    # 1. Hierarchy.
    progress("Identifying the structure of the taxonomy")
    structure = _ask_json(llm, string(document, summary, "\n", _STRUCTURE_TASK))
    root_name = something(_name(structure === nothing ? nothing : get(structure, "root", nothing)),
                          target.subject, target.title, "Taxonomy")
    root = add!(root_name, nothing; metadata=Dict{String,Any}("role" => "root"))
    entries = structure === nothing ? [] : get(structure, "categories", [])
    entries isa AbstractVector || (entries = [])
    if isempty(entries)
        push!(notes, "the model did not describe the taxonomy's structure; used the categories identified first")
        entries = [Dict("name" => c, "parent" => root_name) for c in target.categories]
    end
    pending = Pair{String,Union{Nothing,String}}[]   # category key => parent name
    for entry in entries
        entry isa AbstractDict || continue
        name = _name(get(entry, "name", nothing))
        (name === nothing || _key(name) == root) && continue
        metadata = Dict{String,Any}()
        evidence = _name(get(entry, "evidence", nothing))
        evidence === nothing || (metadata["evidence"] = evidence)
        get(entry, "proposed", false) === true && (metadata["proposed"] = true)
        key = add!(name, root; metadata=metadata)
        push!(pending, key => _name(get(entry, "parent", nothing)))
    end
    for (key, parent_name) in pending
        parent_name === nothing && continue
        parent_key = _key(parent_name)
        if parent_key == key
            continue
        elseif haskey(concepts, parent_key)
            concepts[key].parent = parent_key
        else
            push!(notes, "category '$(concepts[key].name)': unknown parent '$parent_name'; placed under the root")
        end
    end

    # 2. Higher-level groups, asked on their own because models tend to list the
    #    first level they see and skip grouping levels.
    top_level = [key for key in order if key != root && concepts[key].parent == root]
    if length(top_level) >= 3
        progress("Checking whether the categories are grouped")
        answer = _ask_json(llm, string(document, summary, "\n", _grouping_task([concepts[k].name for k in top_level])))
        groups = answer === nothing ? [] : get(answer, "groups", [])
        groups isa AbstractVector || (groups = [])
        claimed = Set{String}()
        for group in groups
            group isa AbstractDict || continue
            group_name = _name(get(group, "name", nothing))
            members = get(group, "members", [])
            (group_name === nothing || !(members isa AbstractVector)) && continue
            haskey(concepts, _key(group_name)) && continue
            member_keys = unique([_key(m) for m in members if _name(m) !== nothing])
            member_keys = [k for k in member_keys if k in top_level && !(k in claimed)]
            length(member_keys) >= 2 || continue
            metadata = Dict{String,Any}("role" => "group")
            evidence = _name(get(group, "evidence", nothing))
            evidence === nothing || (metadata["evidence"] = evidence)
            group_key = add!(group_name, root; metadata=metadata)
            for key in member_keys
                concepts[key].parent = group_key
                push!(claimed, key)
            end
        end

        # Place each category left outside the groups with its own short question.
        group_keys = [k for k in order if get(concepts[k].metadata, "role", "") == "group"]
        if !isempty(group_keys)
            group_names = [concepts[k].name for k in group_keys]
            for key in top_level
                key in claimed && continue
                progress("Placing $(concepts[key].name) in a group")
                placement = _ask_json(llm, string(document, summary, "\n",
                                                  _placement_task(concepts[key].name, group_names)))
                placement === nothing && continue
                chosen = _name(get(placement, "group", nothing))
                evidence = _name(get(placement, "evidence", nothing))
                # Trust only quotes found in the document; when the quote names
                # one group, it decides over the model's own answer.
                (evidence === nothing || !occursin(_normalized(evidence), document_text)) && continue
                named = _group_named_in(evidence, group_names)
                named === nothing || (chosen = named)
                chosen === nothing && continue
                group_key = _key(chosen)
                group_key in group_keys || continue
                concepts[key].parent = group_key
                concepts[key].metadata["group_evidence"] = evidence
            end
        end
    end

    # 3. Each category's definition and named sub-categories.
    categories = [key for key in order if key != root]
    for (index, key) in enumerate(categories)
        concept = concepts[key]
        progress("Describing category $index of $(length(categories)): $(concept.name)")
        parent_name = concept.parent === nothing ? root_name : concepts[concept.parent].name
        others = [concepts[k].name for k in categories if k != key]
        details = _ask_json(llm, string(document, summary, "\n", _category_task(concept.name, parent_name, others)))
        if details === nothing
            push!(notes, "no usable description for category '$(concept.name)'")
            continue
        end
        concept.description = _definition(get(details, "definition", nothing))
        subcategories = get(details, "subcategories", [])
        subcategories isa AbstractVector || continue
        added = 0
        for sub in subcategories
            added >= _STAGED_MAX_SUBCATEGORIES && break
            sub isa AbstractDict || continue
            sub_name = _name(get(sub, "name", nothing))
            (sub_name === nothing || haskey(concepts, _key(sub_name))) && continue
            add!(sub_name, key; description=_definition(get(sub, "definition", nothing)),
                 metadata=Dict{String,Any}("level" => "subcategory"))
            added += 1
        end
    end

    # 4. Relationships between the categories.
    progress("Finding relationships between categories")
    names = [concepts[k].name for k in order]
    answer = _ask_json(llm, string(document, summary, "\n", _relationship_task(names)))
    found = answer === nothing ? [] : get(answer, "relationships", [])
    found isa AbstractVector || (found = [])
    answer === nothing && push!(notes, "no usable answer about relationships")
    relationships = Tuple{String,String,String,Dict{String,Any}}[]
    seen = Set{Tuple{String,String,String}}()
    for item in found
        item isa AbstractDict || continue
        source, target_name = _name(get(item, "source", nothing)), _name(get(item, "target", nothing))
        verb = _name(get(item, "relationship", get(item, "name", nothing)))
        (source === nothing || target_name === nothing || verb === nothing) && continue
        s, t = _key(source), _key(target_name)
        if !haskey(concepts, s) || !haskey(concepts, t)
            push!(notes, "skipped relationship '$source $verb $target_name': not between categories of the taxonomy")
            continue
        end
        (s == t || concepts[s].parent == t || concepts[t].parent == s) && continue
        (s, lowercase(verb), t) in seen && continue
        push!(seen, (s, lowercase(verb), t))
        metadata = Dict{String,Any}()
        evidence = _name(get(item, "evidence", nothing))
        evidence === nothing || (metadata["evidence"] = evidence)
        push!(relationships, (s, verb, t, metadata))
    end

    # 5. Assemble the template with generated identifiers.
    ids = Dict{String,String}()
    used = Set{String}()
    function new_id(text, fallback)
        base = String(strip(replace(lowercase(text), r"[^a-z0-9]+" => "-"), '-'))
        isempty(base) && (base = fallback)
        candidate, counter = base, 2
        while candidate in used
            candidate = "$base-$counter"
            counter += 1
        end
        push!(used, candidate)
        return candidate
    end
    for key in order
        ids[key] = new_id(concepts[key].name, "concept")
    end
    template_concepts = [
        Concept(ids[key]; name=concepts[key].name, description=concepts[key].description,
                parent=concepts[key].parent === nothing ? nothing : ids[concepts[key].parent],
                metadata=concepts[key].metadata)
        for key in order]
    template_relationships = [
        ObjectRelationship(new_id("$(ids[s])-$(verb)-$(ids[t])", "relationship"); name=verb,
                           source=ids[s], target=ids[t], metadata=metadata)
        for (s, verb, t, metadata) in relationships]
    metadata = Dict{String,Any}("extraction" => "staged")
    target.title === nothing || (metadata["label"] = target.title)
    target.location === nothing || (metadata["source_location"] = target.location)
    template = IntermediateTemplate(; concepts=template_concepts, relationships=template_relationships,
                                    metadata=metadata)
    return template, notes
end
