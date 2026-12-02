export repair

_slug(text::AbstractString) = strip(replace(lowercase(text), r"[^a-z0-9]+" => "-"), '-')
_present(value) = !isnothing(value) && !isempty(strip(value))

"""
    repair(template) -> (IntermediateTemplate, Vector{String})

Fix the structural mistakes language models commonly make, so that small local
models can still produce a usable template, and describe every change made:

- a concept without a name or label gets its ID as label; repeated concept IDs
  keep the first concept;
- references (parents, relationship sources and targets, property domains)
  written as a concept's name or label instead of its ID are resolved to the ID;
- unknown or self-referencing parents are removed, and parent cycles are broken;
- relationship and property IDs that repeat another ID get a unique suffix;
- relationships without a name or with an unresolvable end, and properties
  without a name or type, are dropped; an unresolvable domain is removed.

Nothing is invented: content the repair cannot place is dropped and reported.
Run `validate` on the result as usual.
"""
function repair(template::IntermediateTemplate)
    notes = String[]
    used = Set{String}()

    concepts = Concept[]
    for concept in template.concepts
        if !_present(concept.id)
            push!(notes, "dropped a concept without an ID")
            continue
        end
        if concept.id in used
            push!(notes, "dropped a second concept with ID '$(concept.id)'")
            continue
        end
        push!(used, concept.id)
        labels = filter(_present, concept.labels)
        name = _present(concept.name) ? concept.name : nothing
        if name === nothing && isempty(labels)
            push!(labels, concept.id)
            push!(notes, "concept '$(concept.id)' had no name; used its ID as label")
        end
        push!(concepts, Concept(concept.id, name, labels, concept.description, concept.parent,
                                concept.metadata))
    end

    # Look concepts up by ID, name, or label, exactly or as a slug.
    lookup = Dict{String,String}()
    for concept in concepts
        for key in Iterators.flatten(([concept.id], something.([concept.name], ""), concept.labels))
            _present(key) || continue
            get!(lookup, lowercase(strip(key)), concept.id)
            get!(lookup, _slug(key), concept.id)
        end
    end
    concept_ids = Set(c.id for c in concepts)
    function resolve(reference)
        _present(reference) || return nothing
        reference in concept_ids && return reference
        return get(lookup, lowercase(strip(reference)), get(lookup, _slug(reference), nothing))
    end

    for (index, concept) in enumerate(concepts)
        parent = resolve(concept.parent)
        if _present(concept.parent) && parent === nothing
            push!(notes, "removed unknown parent '$(concept.parent)' of concept '$(concept.id)'")
        elseif parent !== nothing && parent != concept.parent
            push!(notes, "concept '$(concept.id)': parent '$(concept.parent)' resolved to '$parent'")
        end
        if parent == concept.id
            push!(notes, "removed concept '$(concept.id)' as its own parent")
            parent = nothing
        end
        concepts[index] = Concept(concept.id, concept.name, concept.labels, concept.description,
                                  parent, concept.metadata)
    end

    # Break parent cycles by detaching the concept that closes each cycle.
    position = Dict(c.id => i for (i, c) in enumerate(concepts))
    for start in eachindex(concepts)
        seen = Set{String}()
        current = concepts[start].id
        while true
            push!(seen, current)
            parent = concepts[position[current]].parent
            parent === nothing && break
            if parent in seen
                c = concepts[position[current]]
                concepts[position[current]] = Concept(c.id, c.name, c.labels, c.description, nothing, c.metadata)
                push!(notes, "broke a parent cycle by removing the parent of concept '$(c.id)'")
                break
            end
            current = parent
        end
    end

    function unique_id(id, fallback, suffix)
        base = _present(id) ? String(id) : String(_slug(fallback))
        isempty(base) && (base = suffix)
        candidate = base in used ? "$base-$suffix" : base
        counter = 2
        while candidate in used
            candidate = "$base-$suffix-$counter"
            counter += 1
        end
        candidate != id && _present(id) && push!(notes, "renamed repeated ID '$id' to '$candidate'")
        push!(used, candidate)
        return candidate
    end

    relationships = ObjectRelationship[]
    for relationship in template.relationships
        label = _present(relationship.name) ? relationship.name : something(relationship.id, "")
        source, target = resolve(relationship.source), resolve(relationship.target)
        if !_present(relationship.name) || source === nothing || target === nothing
            missing_parts = String[]
            _present(relationship.name) || push!(missing_parts, "a name")
            source === nothing && push!(missing_parts, "a known source")
            target === nothing && push!(missing_parts, "a known target")
            push!(notes, "dropped relationship '$label': it has no $(join(missing_parts, " or "))")
            continue
        end
        id = unique_id(relationship.id, relationship.name, "relationship")
        push!(relationships, ObjectRelationship(id, relationship.name, source, target,
                                                relationship.description, relationship.metadata))
    end

    properties = DataProperty[]
    for property in template.properties
        label = _present(property.name) ? property.name : something(property.id, "")
        if !_present(property.name) || !_present(property.value_type)
            push!(notes, "dropped property '$label': it has no name or value type")
            continue
        end
        domain = resolve(property.domain)
        if _present(property.domain) && domain === nothing
            push!(notes, "property '$label': removed unknown domain '$(property.domain)'")
        end
        id = unique_id(property.id, property.name, "property")
        push!(properties, DataProperty(id, property.name, property.value_type, property.description,
                                       domain, property.metadata))
    end

    repaired = IntermediateTemplate(template.schema_version, concepts, relationships, properties,
                                    template.metadata)
    return repaired, notes
end
