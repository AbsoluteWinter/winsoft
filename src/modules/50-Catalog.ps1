# ==============================================================================
# BUILT-IN CATALOG
# ==============================================================================
#{EmbeddedCatalogJson}

function Get-SelectedCatalog {
    if ([string]::IsNullOrWhiteSpace($CatalogPath)) { return Read-AppCatalog -Json $EmbeddedCatalogJson }
    return Read-AppCatalog -Path $CatalogPath
}
$CatalogLabel = if ([string]::IsNullOrWhiteSpace($CatalogPath)) { "built in (v$ScriptVersion)" } else { $CatalogPath }

