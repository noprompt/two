{-# LANGUAGE GADTs #-}
module Language.Two.Environment
    ( Environment
    , empty
    , getDef
    , getObject
    , getSeed
    , getVar
    , setDef
    , setObject
    , setSeed
    , setVar )
where

import Data.Map (Map)
import qualified Data.Map as Map

import Language.Two.AST
    ( Control
    , Object (..)
    , Var )
    
import Language.Two.TypeClasses
    ( Representable (..) )


data Environment where
    Environment ::
        { getDefs   :: Map String Control
        , getObject :: Object
        , getVars   :: Map Var Object
        , getSeed   :: Int
        } -> Environment
    deriving (Show)
        
empty :: Environment
empty = Environment 
    { getDefs   = Map.empty
    , getObject = OInt 2 
    , getVars   = Map.empty
    , getSeed   = 0 }

getDef :: String -> Environment -> Maybe Control
getDef s = Map.lookup s . getDefs

setDef :: String -> Control -> Environment -> Environment
setDef s c e = e { getDefs = Map.insert s c (getDefs e) }

setObject :: Object -> Environment -> Environment
setObject o e = e { getObject = o }

getVar :: Var -> Environment -> Maybe Object
getVar v = Map.lookup v . getVars

setVar :: Var -> Object -> Environment -> Environment
setVar v o e = e { getVars = Map.insert v o (getVars e) }

setSeed :: Int -> Environment -> Environment
setSeed i e = e { getSeed = i }


-- instance Representable Map where
--     repr :: Environment -> String
--     -- repr e = "{"
--     --     ++ showDefs e
--     --     ++ showObject e
--     --     ++ showVars e
--     --     ++ showSeed e
--     --     ++ "}"
--     --     where
--     --         showDefs = Map.foldrWithKey showDef ""
--     --         showDef k v s = k ++ " = " ++ repr v ++ ", " ++ s
--     --         showObject e = repr (getObject e) ++ ", "
--     --         showVars = Map.foldrWithKey showVar ""
--     --         showVar k v s = repr k ++ " = " ++ repr v ++ ", " ++ s
--     --         showSeed e = show (getSeed e)