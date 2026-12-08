using Dates
using GitHub
using AutoMerge
using Test

# A stand-in for the GitHub API: the functions that `cron_or_api_build` calls on the API get
# methods for it below, which record what was merged.
Base.@kwdef mutable struct MockStackAPI <: GitHub.GitHubAPI
    # The `merge_decision` result for each pull request number
    decisions::Dict{Int,Any} = Dict{Int,Any}()
    # `(below_sha, sha)` pairs for which `head_builds_on` is false
    not_built_on::Set{Tuple{String,String}} = Set{Tuple{String,String}}()
    # The open pull requests and stacks of the repository
    open_prs::Vector{GitHub.PullRequest} = GitHub.PullRequest[]
    stacks::Vector{Any} = Any[]
    # `(:pr, number, sha)` for each pull request merged on its own, and
    # `(:stack, top number, sha)` for each stack merged
    merged::Vector{Tuple{Symbol,Int,String}} = Tuple{Symbol,Int,String}[]
end

function AutoMerge.merge_decision(
    registry_config::AutoMerge.RegistryConfiguration,
    merge_config::AutoMerge.MergePRsConfiguration,
    api::MockStackAPI,
    pr::GitHub.PullRequest,
    registry_repo::GitHub.Repo;
    kwargs...,
)
    return get(api.decisions, pr.number, "sha$(pr.number)")
end
function AutoMerge.head_builds_on(
    api::MockStackAPI, registry_repo::GitHub.Repo, below_sha::AbstractString, sha::AbstractString; auth
)
    return (below_sha, sha) ∉ api.not_built_on
end
function AutoMerge.merge!(
    api::MockStackAPI, registry_repo::GitHub.Repo, pr::GitHub.PullRequest, sha::AbstractString; auth
)
    push!(api.merged, (:pr, pr.number, sha))
    return nothing
end
function AutoMerge.merge_stack!(
    api::MockStackAPI, registry_repo::GitHub.Repo, top_pr::GitHub.PullRequest, sha::AbstractString; auth
)
    push!(api.merged, (:stack, top_pr.number, sha))
    return nothing
end

function AutoMerge.get_all_pull_requests(
    api::MockStackAPI, repo::GitHub.Repo, state::String; auth::GitHub.Authorization
)
    return copy(api.open_prs)
end
function AutoMerge.all_current_stacks(
    api::MockStackAPI, registry_repo::GitHub.Repo; auth::GitHub.Authorization
)
    return AutoMerge.current_stacks(api.stacks)
end

AutoMerge.maybe_create_blocked_label(api::MockStackAPI, repo::GitHub.Repo; options...) = nothing

@testset "MockStackAPI methods are unambiguous" begin
    @test isempty(filter(Test.detect_ambiguities(AutoMerge)) do (m1, m2)
        any(m -> occursin("MockStackAPI", string(m.sig)), (m1, m2))
    end)
end

const STACK_REGISTRY = "Org/Registry"

function stack_pr(n::Int, base::String)
    return GitHub.PullRequest(;
        number=n,
        state="open",
        base=GitHub.Branch(; ref=base),
        head=GitHub.Branch(; ref="branch-$n", sha="sha$n"),
    )
end

stack_registry_config(; read_only=false) = AutoMerge.RegistryConfiguration(;
            registry=STACK_REGISTRY,
            authorized_authors=["JuliaRegistrator"],
            authorized_authors_special_jll_exceptions=["jlbuild"],
            new_package_waiting_minutes=Dates.Minute(0),
            new_jll_package_waiting_minutes=Dates.Minute(0),
            new_version_waiting_minutes=Dates.Minute(0),
            new_jll_version_waiting_minutes=Dates.Minute(0),
            read_only,
        )

# Run `cron_or_api_build` on `args` (a pull request, a stack, or nothing for the whole
# repository) and return what was merged
function build!(api, args...; read_only=false)
    AutoMerge.cron_or_api_build(
        stack_registry_config(; read_only),
        AutoMerge.MergePRsConfiguration(),
        api,
        args...,
        GitHub.Repo(; full_name=STACK_REGISTRY);
        auth=GitHub.AnonymousAuth(),
        whoami="bot",
        all_statuses=["automerge/decision"],
        all_check_runs=String[],
    )
    return api.merged
end

# The stack 1 ← 2 ← 3
stack123() = [stack_pr(1, "master"), stack_pr(2, "branch-1"), stack_pr(3, "branch-2")]

stack_json(number, base, open, states) = Dict(
            "number" => number,
            "base" => Dict("ref" => base),
            "open" => open,
            "pull_requests" => [
                Dict("number" => n, "state" => s, "head" => Dict("ref" => "branch-$n", "sha" => "sha$n"))
                for (n, s) in states
            ],
        )

@testset "Stacks" begin
    @testset "current_stacks" begin
        stacks = AutoMerge.current_stacks([
            stack_json(10, "master", true, [1 => "open", 2 => "open", 3 => "open"]),
            stack_json(11, "master", false, [4 => "closed", 5 => "closed"]),
            stack_json(12, "master", true, [6 => "closed", 7 => "open", 8 => "open"]),
            stack_json(13, "other", true, [9 => "open"]),
        ])
        @test stacks == [
            (; base="master", numbers=[1, 2, 3]),
            (; base="master", numbers=[7, 8]),
            (; base="other", numbers=[9]),
        ]
    end

    @testset "a pull request in no stack is merged on its own" begin
        @test build!(MockStackAPI(), stack_pr(1, "master")) == [(:pr, 1, "sha1")]
    end

    @testset "a stack" begin
        @testset "is merged at once once every pull request in it may be merged" begin
            @test build!(MockStackAPI(), stack123()) == [(:stack, 3, "sha3")]
        end

        @testset "is not merged unless every pull request in it may be merged" begin
            for n in 1:3
                api = MockStackAPI(; decisions=Dict{Int,Any}(n => nothing))
                @test isempty(build!(api, stack123()))
            end
        end

        @testset "is not merged if a head does not build on the one below" begin
            api = MockStackAPI(; not_built_on=Set([("sha2", "sha3")]))
            @test isempty(build!(api, stack123()))
        end

        @testset "is not merged in read_only mode" begin
            @test isempty(build!(MockStackAPI(), stack123(); read_only=true))
        end
    end

    @testset "the cron job merges pull requests in no stack on their own, and stacks at once, into master only" begin
        api = MockStackAPI(;
            open_prs=[
                stack123()..., stack_pr(4, "master"), stack_pr(5, "branch-4"), stack_pr(6, "gone"),
                stack_pr(7, "other"), stack_pr(8, "branch-7"),
            ],
            stacks=[
                stack_json(10, "master", true, [1 => "open", 2 => "open", 3 => "open"]),
                stack_json(11, "other", true, [7 => "open", 8 => "open"]),
            ],
        )
        @test sort(build!(api)) == sort([(:pr, 4, "sha4"), (:stack, 3, "sha3")])
    end
end
