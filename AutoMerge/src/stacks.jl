# Stacks of registration pull requests.
#
# A stack is a chain of pull requests linked through GitHub's pull request stacks
# (https://gh.io/stacks), e.g. as opened by BinaryBuilder2: the bottom one targets the
# registry's master branch and every other one targets the head branch of the pull request
# below it. The check of each pull request runs on its merge into its base branch, so it sees
# the registrations below it. Once every pull request in a stack may be merged, AutoMerge
# merges the whole stack at once, which GitHub does all-or-nothing, as one squash commit per
# pull request.

# The GitHub REST API version that documents the asynchronous merge of stacks
const STACKS_API_HEADERS = Dict("X-GitHub-Api-Version" => "2026-03-10")

"""
    all_current_stacks(api, registry_repo; auth)

The open pull request stacks of `registry_repo`, each as a `NamedTuple` `(; base, numbers)`:
the branch the stack targets, and the numbers of its open pull requests from bottom to top.

The Stacks API cannot filter by state, so this pages through every stack of the repository.
"""
function all_current_stacks(
    api::GitHub.GitHubAPI, registry_repo::GitHub.Repo; auth::GitHub.Authorization
)
    stacks, _ = my_retry(
        () -> GitHub.gh_get_paged_json(
            api,
            "/repos/$(registry_repo.full_name)/stacks";
            auth=auth,
            headers=copy(STACKS_API_HEADERS),
            params=Dict("per_page" => 100),
        ),
    )
    return current_stacks(stacks)
end

"""
    current_stacks(stacks_json)

The open stacks among `stacks_json`, as returned by the Stacks API, in the form returned by
[`all_current_stacks`](@ref).
"""
function current_stacks(stacks_json::AbstractVector)
    stacks = @NamedTuple{base::String, numbers::Vector{Int}}[]
    for stack in stacks_json
        stack["open"] || continue
        numbers = Int[pr["number"] for pr in stack["pull_requests"] if pr["state"] == "open"]
        isempty(numbers) || push!(stacks, (; base=String(stack["base"]["ref"]), numbers))
    end
    return stacks
end

"""
    head_builds_on(api, registry_repo, below_sha, sha; auth)

Whether commit `sha` is `below_sha` or a descendant of it.
"""
function head_builds_on(
    api::GitHub.GitHubAPI,
    registry_repo::GitHub.Repo,
    below_sha::AbstractString,
    sha::AbstractString;
    auth::GitHub.Authorization,
)
    below_sha == sha && return true
    comparison = GitHub.gh_get_json(
        api, "/repos/$(registry_repo.full_name)/compare/$(below_sha)...$(sha)"; auth=auth
    )
    return comparison["status"] in ("ahead", "identical")
end

"""
    cron_or_api_build(registry_config, merge_config, api, stack, registry_repo; auth, whoami, all_statuses, all_check_runs)

Merge the `stack` of pull requests (ordered from bottom to top) if every pull request in it
meets the criteria for automerging (see [`merge_decision`](@ref)) and, above the bottom, its
approved head builds on the approved head of the pull request below it. Otherwise merge none
of it. The stack is merged at once, through [`merge_stack!`](@ref).
"""
function cron_or_api_build(
    registry_config::RegistryConfiguration,
    merge_config::MergePRsConfiguration,
    api::GitHub.GitHubAPI,
    stack::AbstractVector{GitHub.PullRequest},
    registry_repo::GitHub.Repo;
    auth::GitHub.Authorization,
    whoami::String,
    all_statuses::AbstractVector{<:AbstractString},
    all_check_runs::AbstractVector{<:AbstractString},
)
    desc = join(("#$(number(pr))" for pr in stack), " ← ")
    shas = map(stack) do pr
        merge_decision(
            registry_config,
            merge_config,
            api,
            pr,
            registry_repo;
            auth=auth,
            whoami=whoami,
            all_statuses=all_statuses,
            all_check_runs=all_check_runs,
        )
    end
    if any(isnothing, shas)
        @info("Stack: $(desc). Decision: do not merge, as not every pull request in it may be merged.")
        return nothing
    end
    for i in 2:length(stack)
        if !head_builds_on(api, registry_repo, shas[i - 1], shas[i]; auth=auth)
            @info(
                "Stack: $(desc). Decision: do not merge, as the approved head of " *
                "#$(number(stack[i])) does not build on that of #$(number(stack[i - 1])).",
            )
            return nothing
        end
    end
    @info("Stack: $(desc). Decision: merge now.")
    if registry_config.read_only
        @info "`read_only` mode on; skipping merge"
        return nothing
    end
    merge_stack!(api, registry_repo, last(stack), last(shas); auth=auth)
    return nothing
end

"""
    merge_stack!(api, registry_repo, top_pr, approved_top_sha; auth)

Squash-merge the stack that `top_pr` tops, provided the head of `top_pr` is still
`approved_top_sha`, through GitHub's asynchronous merge, which merges every open pull
request below `top_pr` too. GitHub merges the stack all-or-nothing, as one squash commit per
pull request. Waits for the result of the merge and logs it; a failed merge is logged rather
than thrown.
"""
function merge_stack!(
    api::GitHub.GitHubAPI,
    registry_repo::GitHub.Repo,
    top_pr::GitHub.PullRequest,
    approved_top_sha::AbstractString;
    auth::GitHub.Authorization,
)
    endpoint = "/repos/$(registry_repo.full_name)/pulls/$(number(top_pr))/merge-async"
    result = GitHub.gh_put_json(
        api,
        endpoint;
        auth=auth,
        headers=copy(STACKS_API_HEADERS),
        params=Dict("merge_method" => "squash", "sha" => approved_top_sha),
    )
    for _ in 1:60
        result["status"] == "pending" || break
        sleep(5)
        uuid = result["details"]["uuid"]
        result = GitHub.gh_get_json(
            api, "$(endpoint)/$(uuid)"; auth=auth, headers=copy(STACKS_API_HEADERS)
        )
    end
    if result["status"] in ("merged", "enqueued")
        @info("The stack topped by #$(number(top_pr)) was $(result["status"]).")
    else
        @error("Merging the stack topped by #$(number(top_pr)) did not succeed", result)
    end
    return nothing
end
