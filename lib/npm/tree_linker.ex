defmodule NPM.TreeLinker do
  @moduledoc """
  Links packages from the tree resolver into node_modules.

  Supports nested node_modules for packages that need different versions
  than what's hoisted at the top level.
  """

  @type resolved :: NPM.TreeResolver.resolved()
  @type strategy :: :symlink | :copy

  @doc """
  Link resolved packages into node_modules.

  Handles both hoisted (top-level) and nested packages.
  """
  @spec link(resolved(), String.t(), strategy()) :: :ok | {:error, term()}
  def link(resolved, node_modules_dir \\ "node_modules", strategy \\ default_strategy()) do
    all_packages = Map.merge(
      Map.new(resolved.hoisted, fn {name, info} -> {{:hoisted, name}, info} end),
      Map.new(resolved.nested, fn {path, info} -> {{:nested, path}, info} end)
    )

    with :ok <- populate_cache(all_packages) do
      create_node_modules(resolved, node_modules_dir, strategy)
    end
  end

  defp populate_cache(packages) do
    packages
    |> Task.async_stream(
      fn {{_type, _path}, info} ->
        # Extract package name from the info (for nested, path contains the full path)
        name = extract_package_name(info)
        NPM.Cache.ensure(name, info.version, info.tarball, info.integrity)
      end,
      max_concurrency: 8,
      timeout: 60_000
    )
    |> Enum.reduce(:ok, fn
      {:ok, {:ok, _}}, acc -> acc
      {:ok, :ok}, acc -> acc
      {:ok, {:error, reason}}, _ -> {:error, reason}
      {:exit, reason}, _ -> {:error, reason}
    end)
  end

  defp extract_package_name(info) do
    # Extract package name from tarball URL
    # e.g., "https://registry.npmjs.org/chalk/-/chalk-5.6.2.tgz"
    info.tarball
    |> String.split("/")
    |> Enum.take_while(&(&1 != "-"))
    |> Enum.drop(3)  # Drop https:, "", registry.npmjs.org
    |> Enum.join("/")
  end

  defp create_node_modules(resolved, node_modules_dir, strategy) do
    File.mkdir_p!(node_modules_dir)

    # Link hoisted packages
    Enum.each(resolved.hoisted, fn {name, info} ->
      cache_path = NPM.Cache.package_dir(name, info.version)
      target = Path.join(node_modules_dir, name)
      link_package(cache_path, target, strategy)
    end)

    # Link nested packages
    Enum.each(resolved.nested, fn {nested_path, info} ->
      # nested_path is like "cli-highlight/node_modules/chalk"
      name = nested_path |> String.split("/") |> List.last()
      cache_path = NPM.Cache.package_dir(name, info.version)
      target = Path.join(node_modules_dir, nested_path)
      link_package(cache_path, target, strategy)
    end)

    :ok
  end

  defp link_package(source, target, strategy) do
    # Ensure parent directory exists
    target |> Path.dirname() |> File.mkdir_p!()

    # Remove existing
    File.rm_rf!(target)

    # Link or copy
    case strategy do
      :symlink -> File.ln_s!(source, target)
      :copy -> File.cp_r!(source, target)
    end
  end

  defp default_strategy do
    case :os.type() do
      {:unix, _} -> :symlink
      _ -> :copy
    end
  end
end
