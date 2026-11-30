on run
    set projectFolder to choose folder with prompt "Choose the extracted shazam-history-importer folder."
    set projectPath to POSIX path of projectFolder
    try
        do shell script "/usr/bin/xcrun --find swiftc"
        do shell script "/bin/bash " & quoted form of (projectPath & "scripts/build.sh")
        do shell script "/usr/bin/open " & quoted form of (projectPath & "dist/Shazam History Importer.app")
    on error errorMessage number errorNumber
        if errorNumber is not -128 then
            display alert "Shazam History Importer could not build" message errorMessage as critical
        end if
    end try
end run
