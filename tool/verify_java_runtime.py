"""Validate the selected JDK before running any verification gates."""
import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys


def probe(executable, *args):
    # Launcher banners and JVM properties can contain option values. Keep both
    # streams in this process and report only the result of the check.
    try:
        result = subprocess.run(
            [executable, *args], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            text=True, errors='replace',
        )
    except OSError:
        raise SystemExit(f'Verification could not execute {executable.name} from JAVA_HOME.')
    if result.returncode:
        print(f'Verification {executable.name} version probe failed (exit {result.returncode}).',
              file=sys.stderr)
        raise SystemExit(result.returncode if result.returncode > 0 else 128 - result.returncode)
    return result.stdout


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--ci', action='store_true', help='Require JDK 21 and check job PATH.')
    ci = parser.parse_args().ci
    requirement = 'JDK 21' if ci else 'JDK 21+'
    selected = os.environ.get('JAVA_HOME')
    if not selected:
        raise SystemExit(f'Verification requires {requirement}; set JAVA_HOME.')
    home = Path(selected)
    resolved_home = home.resolve()
    java, javac = home / 'bin' / 'java', home / 'bin' / 'javac'
    for executable in (java, javac):
        if not executable.is_file() or not os.access(executable, os.X_OK):
            raise SystemExit(f'Verification requires a complete {requirement} at JAVA_HOME.')
        resolved_executable = executable.resolve()
        if resolved_executable.parent.parent != resolved_home:
            raise SystemExit('Verification java/javac must belong to the same JAVA_HOME.')
        if ci:
            job_executable = shutil.which(executable.name)
            if not job_executable or Path(job_executable).resolve() != resolved_executable:
                raise SystemExit('Verification job PATH must select java/javac from JAVA_HOME.')

    settings = probe(java, '-XshowSettings:properties', '-version')
    compiler = probe(javac, '-version')
    runtime_versions = re.findall(r'^(?:openjdk|java) version "([0-9]+)(?:[.+-][0-9A-Za-z.+-]+)?"(?:[ \t].*)?$',
                                  settings, re.M)
    spec_versions = re.findall(r'^[ \t]*java\.specification\.version = ([0-9]+)[ \t]*$', settings, re.M)
    compiler_versions = re.findall(r'^javac ([0-9]+)(?:[.+-][0-9A-Za-z.+-]+)?[ \t]*$', compiler, re.M)
    version_error = f'Verification requires matching java/javac {requirement}; set JAVA_HOME.'
    if len(runtime_versions) != 1 or runtime_versions != spec_versions or runtime_versions != compiler_versions:
        raise SystemExit(version_error)
    major = int(runtime_versions[0])
    if major < 21 or (ci and major != 21):
        raise SystemExit(version_error)

    home_error = 'Verification java.home differs from JAVA_HOME.'
    runtime_homes = re.findall(r'^[ \t]*java\.home = (.+)$', settings, re.M)
    if len(runtime_homes) != 1:
        raise SystemExit(home_error)
    try:
        runtime_home = Path(runtime_homes[0]).resolve()
    except (OSError, RuntimeError, ValueError):
        raise SystemExit(home_error)
    if runtime_home != resolved_home:
        raise SystemExit(home_error)
    print(f'Verification JDK: Java {major}')


if __name__ == '__main__':
    main()
