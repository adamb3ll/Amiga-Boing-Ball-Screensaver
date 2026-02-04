#!/bin/bash

# Build and Install Script for Boing Ball Screensaver
# This script builds the screensaver and installs it to ~/Library/Screen Savers

set -e  # Exit on error

# Colours for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Colour

# Get the script directory (project root)
SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
BUILD_DIR="${SCRIPT_DIR}/build"

echo -e "${GREEN}Boing Ball Screensaver - Build and Install${NC}"
echo "=========================================="
echo ""

# Check if CMake is available
if ! command -v cmake &> /dev/null; then
    echo -e "${RED}Error: cmake is not installed${NC}"
    echo "Please install Xcode Command Line Tools:"
    echo "  xcode-select --install"
    exit 1
fi

# Check CMake version
CMAKE_VERSION=$(cmake --version | head -n1 | cut -d' ' -f3)
echo "Using CMake version: ${CMAKE_VERSION}"
echo ""

# Create build directory if it doesn't exist
if [ ! -d "${BUILD_DIR}" ]; then
    echo "Creating build directory..."
    mkdir -p "${BUILD_DIR}"
fi

# Change to build directory
cd "${BUILD_DIR}"

# Configure with CMake
echo -e "${YELLOW}Configuring project with CMake...${NC}"
cmake .. || {
    echo -e "${RED}CMake configuration failed!${NC}"
    exit 1
}
echo ""

# Build the project
echo -e "${YELLOW}Building screensaver...${NC}"
cmake --build . || {
    echo -e "${RED}Build failed!${NC}"
    exit 1
}
echo ""

# Install the screensaver
echo -e "${YELLOW}Installing screensaver to ~/Library/Screen Savers...${NC}"
cmake --install . || {
    echo -e "${RED}Installation failed!${NC}"
    exit 1
}
echo ""

# Success message
echo -e "${GREEN}✓ Build and installation complete!${NC}"
echo ""
echo "The screensaver has been installed to:"
echo "  ~/Library/Screen Savers/BoingBallSaver.saver"
echo ""
echo "To enable it:"
echo "  1. Open System Settings → Desktop & Dock → Screen Saver"
echo "  2. Select 'Boing Ball' from the list"
echo "  3. Click 'Screen Saver Options' to configure"
echo ""

